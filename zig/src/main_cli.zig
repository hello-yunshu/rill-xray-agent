//! rill-xray-agent (native Zig): operator CLI client for the Runtime IPC.
//!
//! Contract parity with the former `python/rill_xray_agent/cli.py`:
//!   * identical subcommand surface, defaults, bodies and capability mapping;
//!   * envelope `{schemaVersion:3, requestId, capability, method, body}`;
//!   * Unix-socket framing (newline-delimited canonical JSON, 1 MiB cap,
//!     5 s deadline), fail-closed on connect/read/parse errors;
//!   * `--json` only selects between the human diagnose rendering and the
//!     stable machine-readable JSON (the JSON payload is identical);
//!   * exit codes: 0 ok, 1 runtime/contract error, 2 usage error.
//!
//! `rillml <cmd>` lifecycle operations are root-only and operate the ROOT-owned
//! RillML tree directly (never through the Runtime IPC, which is read-only for
//! RillML) via the native lifecycle manager in `rillml_lifecycle.zig`.
const std = @import("std");
const lib = @import("lib.zig");
const util = lib.util;
const ipc = lib.ipc;
const lifecycle = @import("rillml_lifecycle.zig");

const DEFAULT_SOCKET = "/run/rill-xray-agent/runtime.sock";
const DEFAULT_RILLML_ROOT = "/var/lib/rill-xray-agent-rillml";

const SENTINEL_METHODS = [_][]const u8{ "status", "health", "metrics", "config", "snapshot", "timeline" };
const ROUTE_STAGES = [_][]const u8{ "observe", "assist", "auto" };
const MODES = [_][]const u8{ "normal", "observe-only", "safe-disabled" };
const FEEDBACK_OUTCOMES = [_][]const u8{ "resolved", "not-resolved", "not-applicable" };
const PROBES = [_][]const u8{ "lightweight", "handshake" };

// Flag bit set (per-subcommand allowlist, so an undefined option is a usage
// error exactly like argparse rather than a silently ignored argument).
const FLAG_OPERATIONS: u8 = 1;
const FLAG_LIMIT: u8 = 2;
const FLAG_REASON: u8 = 4;
const FLAG_OUTCOME: u8 = 8;
const FLAG_HELPFUL: u8 = 16;
const FLAG_DIAGNOSIS: u8 = 32;
const FLAG_PROBE: u8 = 64;
const FLAG_DOWNGRADE: u8 = 128;

fn in(list: []const []const u8, v: []const u8) bool {
    for (list) |x| if (util.eql(x, v)) return true;
    return false;
}

fn capability(method: []const u8) []const u8 {
    if (in(&SENTINEL_METHODS, method)) return "sentinel";
    if (util.eql(method, "diagnose")) return "doctor";
    return "route";
}

fn writeOut(bytes: []const u8) void {
    _ = std.os.linux.write(1, bytes.ptr, bytes.len);
}

fn writeErr(bytes: []const u8) void {
    _ = std.os.linux.write(2, bytes.ptr, bytes.len);
}

fn printJson(alloc: std.mem.Allocator, v: util.Value) void {
    const body = util.prettyAlloc(alloc, v) catch return;
    writeOut(body);
    writeOut("\n");
}

fn usageFail(comptime fmt: []const u8, args: anytype) noreturn {
    writeErr("usage: rill-xray-agent [-h] [--socket SOCKET] [--json] [--rillml-root RILLML_ROOT] COMMAND ...\n");
    var buf: [1024]u8 = undefined;
    const msg = std.fmt.bufPrint(&buf, fmt, args) catch fmt;
    writeErr("rill-xray-agent: error: ");
    writeErr(msg);
    writeErr("\n");
    std.process.exit(2);
}

fn printHelp() void {
    writeOut(
        \\usage: rill-xray-agent [-h] [--socket SOCKET] [--json] [--rillml-root RILLML_ROOT] COMMAND ...
        \\
        \\commands:
        \\  status | health | metrics | config | snapshot | diagnose
        \\  mode {normal,observe-only,safe-disabled}
        \\  inspect DECISION_ID
        \\  timeline [--limit N]
        \\  route-status | route-history | auto-status | auto-confirm | auto-produce
        \\  route-stage {observe,assist,auto}
        \\  route-plan [--operations JSON]
        \\  route-approve RECOMMENDATION_ID [--operations JSON]
        \\  route-reject RECOMMENDATION_ID [--reason REASON]
        \\  feedback DECISION_ID --outcome OUTCOME --helpful BOOL --diagnosis-correct BOOL
        \\  rillml-status
        \\  rillml {status,resolve,install,upgrade,reinstall,rollback}
        \\          [--probe {lightweight,handshake}] [--allow-downgrade]
        \\
    );
}

fn uuid4(alloc: std.mem.Allocator) ![]u8 {
    var bytes: [16]u8 = undefined;
    util.randomBytes(&bytes);
    bytes[6] = (bytes[6] & 0x0f) | 0x40;
    bytes[8] = (bytes[8] & 0x3f) | 0x80;
    const hex = "0123456789abcdef";
    var out: [36]u8 = undefined;
    var oi: usize = 0;
    for (bytes, 0..) |b, idx| {
        if (idx == 4 or idx == 6 or idx == 8 or idx == 10) {
            out[oi] = '-';
            oi += 1;
        }
        out[oi] = hex[(b >> 4) & 0xf];
        out[oi + 1] = hex[b & 0xf];
        oi += 2;
    }
    return alloc.dupe(u8, &out);
}

fn errorEnvelope(alloc: std.mem.Allocator, code: []const u8, message: []const u8) !util.Value {
    var o = util.objAlloc(alloc);
    try util.putInt(&o, "schemaVersion", 3);
    try util.putStr(&o, "requestId", "local");
    try util.putBool(&o, "ok", false);
    var e = util.objAlloc(alloc);
    try util.putStr(&e, "code", code);
    try util.putStr(&e, "message", message[0..@min(message.len, 512)]);
    try util.put(&o, "error", e);
    return o;
}

fn okEnvelope(alloc: std.mem.Allocator, result: util.Value) !util.Value {
    var o = util.objAlloc(alloc);
    try util.putInt(&o, "schemaVersion", 3);
    try util.putStr(&o, "requestId", "local");
    try util.putBool(&o, "ok", true);
    try util.put(&o, "result", result);
    return o;
}

/// One request/response round-trip. Any transport or parse failure is an error:
/// the caller maps it to the fail-closed `runtimeUnavailable` envelope.
fn callRuntime(alloc: std.mem.Allocator, socket_path: []const u8, method: []const u8, body: util.Value) !util.Value {
    const fd = try ipc.connectUnix(socket_path);
    defer _ = std.os.linux.close(fd);
    var env = util.objAlloc(alloc);
    try util.putInt(&env, "schemaVersion", 3);
    try util.putStr(&env, "requestId", try uuid4(alloc));
    try util.putStr(&env, "capability", capability(method));
    try util.putStr(&env, "method", method);
    try util.put(&env, "body", body);
    const encoded = try util.canonicalAlloc(alloc, env);
    const frame = try std.fmt.allocPrint(alloc, "{s}\n", .{encoded});
    if (!ipc.writeFrame(fd, frame)) return error.WriteFailed;
    const raw = try ipc.readFrame(alloc, fd);
    if (raw.len == 0) return error.EmptyResponse;
    const parsed = try util.parse(alloc, raw);
    if (!util.isObj(parsed.value)) return error.InvalidResponse;
    return parsed.value;
}

const Parsed = struct {
    pos: [4][]const u8 = undefined,
    npos: usize = 0,
    seen: u8 = 0,
    operations_raw: ?[]const u8 = null,
    limit: i64 = 50,
    reason: []const u8 = "operator-rejected",
    outcome: ?[]const u8 = null,
    helpful: ?bool = null,
    diagnosis_correct: ?bool = null,
    probe: []const u8 = "lightweight",
    allow_downgrade: bool = false,

    fn positional(self: *Parsed, comptime name: []const u8) []const u8 {
        if (self.npos < 1) usageFail("the following arguments are required: " ++ name, .{});
        return self.pos[0];
    }
};

fn pyBool(v: []const u8) bool {
    // Case-insensitive membership in {'1','true','yes'} (never a hard error).
    const truthy = [_][]const u8{ "1", "true", "yes" };
    var buf: [8]u8 = undefined;
    if (v.len > buf.len) return false;
    for (v, 0..) |c, i| buf[i] = std.ascii.toLower(c);
    return in(&truthy, buf[0..v.len]);
}

fn needValue(rest: []const [:0]const u8, i: *usize, comptime flag: []const u8) []const u8 {
    if (i.* + 1 >= rest.len) usageFail("argument " ++ flag ++ ": expected one argument", .{});
    i.* += 1;
    return rest[i.*];
}

fn parseSub(rest: []const [:0]const u8, p: *Parsed) void {
    var i: usize = 0;
    while (i < rest.len) : (i += 1) {
        const a = rest[i];
        if (util.eql(a, "--operations")) {
            p.operations_raw = needValue(rest, &i, "--operations");
            p.seen |= FLAG_OPERATIONS;
        } else if (util.eql(a, "--limit")) {
            const raw = needValue(rest, &i, "--limit");
            p.limit = std.fmt.parseInt(i64, raw, 10) catch usageFail("argument --limit: invalid int value: '{s}'", .{raw});
            p.seen |= FLAG_LIMIT;
        } else if (util.eql(a, "--reason")) {
            p.reason = needValue(rest, &i, "--reason");
            p.seen |= FLAG_REASON;
        } else if (util.eql(a, "--outcome")) {
            const raw = needValue(rest, &i, "--outcome");
            if (!in(&FEEDBACK_OUTCOMES, raw)) usageFail("argument --outcome: invalid choice: '{s}'", .{raw});
            p.outcome = raw;
            p.seen |= FLAG_OUTCOME;
        } else if (util.eql(a, "--helpful")) {
            p.helpful = pyBool(needValue(rest, &i, "--helpful"));
            p.seen |= FLAG_HELPFUL;
        } else if (util.eql(a, "--diagnosis-correct")) {
            p.diagnosis_correct = pyBool(needValue(rest, &i, "--diagnosis-correct"));
            p.seen |= FLAG_DIAGNOSIS;
        } else if (util.eql(a, "--probe")) {
            const raw = needValue(rest, &i, "--probe");
            if (!in(&PROBES, raw)) usageFail("argument --probe: invalid choice: '{s}'", .{raw});
            p.probe = raw;
            p.seen |= FLAG_PROBE;
        } else if (util.eql(a, "--allow-downgrade")) {
            p.allow_downgrade = true;
            p.seen |= FLAG_DOWNGRADE;
        } else if (util.startsWith(a, "--")) {
            usageFail("unrecognized arguments: {s}", .{a});
        } else {
            if (p.npos >= p.pos.len) usageFail("unrecognized arguments: {s}", .{a});
            p.pos[p.npos] = a;
            p.npos += 1;
        }
    }
}

fn requireFlags(p: *Parsed, allowed: u8) void {
    const bad = p.seen & ~allowed;
    if (bad == 0) return;
    if (bad & FLAG_OPERATIONS != 0) usageFail("unrecognized arguments: --operations", .{});
    if (bad & FLAG_LIMIT != 0) usageFail("unrecognized arguments: --limit", .{});
    if (bad & FLAG_REASON != 0) usageFail("unrecognized arguments: --reason", .{});
    if (bad & FLAG_OUTCOME != 0) usageFail("unrecognized arguments: --outcome", .{});
    if (bad & FLAG_HELPFUL != 0) usageFail("unrecognized arguments: --helpful", .{});
    if (bad & FLAG_DIAGNOSIS != 0) usageFail("unrecognized arguments: --diagnosis-correct", .{});
    if (bad & FLAG_PROBE != 0) usageFail("unrecognized arguments: --probe", .{});
    usageFail("unrecognized arguments: --allow-downgrade", .{});
}

fn requireNoPositionals(p: *Parsed) void {
    if (p.npos > 0) usageFail("unrecognized arguments: {s}", .{p.pos[0]});
}

fn requirePositionals(p: *Parsed, n: usize, comptime names: []const u8) void {
    if (p.npos < n) usageFail("the following arguments are required: " ++ names, .{});
    if (p.npos > n) usageFail("unrecognized arguments: {s}", .{p.pos[n]});
}

fn parseOperations(alloc: std.mem.Allocator, p: *Parsed) !util.Value {
    const raw = p.operations_raw orelse return util.arrAlloc(alloc);
    const parsed = util.parse(alloc, raw) catch usageFail("argument --operations: invalid JSON value: {s}", .{raw});
    return parsed.value;
}

fn pyStrAlloc(alloc: std.mem.Allocator, v: ?util.Value) []const u8 {
    const val = v orelse return "None";
    return switch (val) {
        .null => "None",
        .bool => |b| if (b) "True" else "False",
        .string => |s| s,
        .integer => |n| std.fmt.allocPrint(alloc, "{d}", .{n}) catch "None",
        else => util.prettyAlloc(alloc, val) catch "None",
    };
}

/// Human-readable diagnosis (never prints secrets); mirrors the former
/// `cli._print_diagnose` byte-for-byte including the `(priority=N)` suffix.
fn printDiagnose(alloc: std.mem.Allocator, result: util.Value) void {
    var buf = std.array_list.Managed(u8).init(alloc);
    appendPrint(alloc, &buf, "Status: {s}\n", .{pyStrAlloc(alloc, util.get(result, "status"))}) catch return;
    appendPrint(alloc, &buf, "Severity: {s}\n", .{pyStrAlloc(alloc, util.get(result, "severity"))}) catch return;
    appendPrint(alloc, &buf, "Confidence: {s}\n", .{pyStrAlloc(alloc, util.get(result, "confidenceBand"))}) catch return;
    const evidence = util.get(result, "evidence") orelse util.objAlloc(alloc);
    appendPrint(alloc, &buf, "Evidence: observation {s} / timeline {s}\n\n", .{
        pyStrAlloc(alloc, util.get(evidence, "observationStatus")),
        pyStrAlloc(alloc, util.get(evidence, "timelineStatus")),
    }) catch return;
    buf.appendSlice("Facts:\n") catch return;
    if (util.get(result, "facts")) |facts| {
        if (util.isArr(facts)) for (facts.array.items) |fact| {
            appendPrint(alloc, &buf, "- {s}\n", .{pyStrAlloc(alloc, fact)}) catch return;
        };
    }
    buf.appendSlice("\nAssessment:\n") catch return;
    if (util.get(result, "inferences")) |inferences| {
        if (util.isArr(inferences)) for (inferences.array.items) |entry| {
            appendPrint(alloc, &buf, "- {s}\n", .{pyStrAlloc(alloc, entry)}) catch return;
        };
    }
    buf.appendSlice("\nRecommendation:\n") catch return;
    var any_rec = false;
    if (util.get(result, "recommendations")) |recs| {
        if (util.isArr(recs)) for (recs.array.items) |rec| {
            if (!util.isObj(rec)) continue;
            any_rec = true;
            appendPrint(alloc, &buf, "- {s} (priority={s})\n", .{
                pyStrAlloc(alloc, util.get(rec, "code")),
                pyStrAlloc(alloc, util.get(rec, "priority")),
            }) catch return;
        };
    }
    if (!any_rec) buf.appendSlice("- none\n") catch return;
    buf.appendSlice("\nLimitations:\n") catch return;
    var any_limit = false;
    if (util.get(result, "limitations")) |limits| {
        if (util.isArr(limits)) for (limits.array.items) |limit| {
            any_limit = true;
            appendPrint(alloc, &buf, "- {s}\n", .{pyStrAlloc(alloc, limit)}) catch return;
        };
    }
    if (!any_limit) buf.appendSlice("- none\n") catch return;
    buf.appendSlice("\nAutomatic execution:\ndisabled\n") catch return;
    writeOut(buf.items);
}

fn appendPrint(alloc: std.mem.Allocator, buf: *std.array_list.Managed(u8), comptime fmt: []const u8, args: anytype) !void {
    try buf.appendSlice(try std.fmt.allocPrint(alloc, fmt, args));
}

fn finish(alloc: std.mem.Allocator, response: util.Value, command: []const u8, json_mode: bool) noreturn {
    const ok = util.getBool(response, "ok") orelse false;
    if (!ok) {
        // The feedback path in the reference CLI raised SystemExit with the
        // compact envelope on stderr; every other error prints the pretty
        // envelope on stdout. Keep both contracts exactly.
        if (util.eql(command, "feedback")) {
            const compact = util.canonicalAlloc(alloc, response) catch std.process.exit(1);
            writeErr(compact);
            writeErr("\n");
            std.process.exit(1);
        }
        printJson(alloc, response);
        std.process.exit(1);
    }
    const result = util.get(response, "result") orelse util.nul();
    if (util.eql(command, "diagnose") and !json_mode) {
        printDiagnose(alloc, result);
        std.process.exit(0);
    }
    printJson(alloc, result);
    std.process.exit(0);
}

fn unavailable(alloc: std.mem.Allocator, err: anyerror) noreturn {
    const message = std.fmt.allocPrint(alloc, "runtime unavailable: {s}", .{@errorName(err)}) catch "runtime unavailable";
    const response = errorEnvelope(alloc, "runtimeUnavailable", message) catch std.process.exit(1);
    printJson(alloc, response);
    std.process.exit(1);
}

/// Root-only RillML lifecycle dispatch (never via the Runtime IPC).
fn runRillml(alloc: std.mem.Allocator, root: []const u8, command: []const u8, p: *Parsed) noreturn {
    if (std.os.linux.geteuid() != 0) {
        const response = errorEnvelope(alloc, "rootRequired", "rillml lifecycle operations require root") catch std.process.exit(1);
        printJson(alloc, response);
        std.process.exit(1);
    }
    var failure = lifecycle.Failure{};
    const result = lifecycle.dispatch(alloc, root, command, .{
        .probe = p.probe,
        .allow_downgrade = p.allow_downgrade,
    }, &failure) catch {
        const code = if (failure.code.len > 0) failure.code else "rillmlError";
        const message = if (failure.message.len > 0) failure.message else "rillml operation failed";
        const response = errorEnvelope(alloc, code, message) catch std.process.exit(1);
        printJson(alloc, response);
        std.process.exit(1);
    };
    const response = okEnvelope(alloc, result) catch std.process.exit(1);
    printJson(alloc, response);
    std.process.exit(0);
}

pub fn main(init: std.process.Init) !void {
    // Oneshot entrypoint: process-lifetime arena-style allocation, no
    // DebugAllocator leak report on exit (stderr must stay clean).
    const alloc = std.heap.smp_allocator;
    util.setEnviron(init.minimal.environ);
    _ = util.setScratch(alloc);
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    var socket_path: []const u8 = DEFAULT_SOCKET;
    var rillml_root: []const u8 = DEFAULT_RILLML_ROOT;
    var json_mode = false;
    var idx: usize = 1;
    while (idx < args.len) : (idx += 1) {
        const a = args[idx];
        if (util.eql(a, "--socket")) {
            socket_path = needValue(args, &idx, "--socket");
        } else if (util.eql(a, "--rillml-root")) {
            rillml_root = needValue(args, &idx, "--rillml-root");
        } else if (util.startsWith(a, "--socket=")) {
            socket_path = a["--socket=".len..];
        } else if (util.startsWith(a, "--rillml-root=")) {
            rillml_root = a["--rillml-root=".len..];
        } else if (util.eql(a, "--json")) {
            json_mode = true;
        } else if (util.eql(a, "-h") or util.eql(a, "--help")) {
            printHelp();
            std.process.exit(0);
        } else if (util.startsWith(a, "-")) {
            usageFail("unrecognized arguments: {s}", .{a});
        } else break;
    }
    if (idx >= args.len) usageFail("the following arguments are required: command", .{});
    const command = args[idx];
    idx += 1;
    const rest = args[idx..];

    var p = Parsed{};
    if (util.eql(command, "rillml")) {
        if (rest.len == 0) usageFail("the following arguments are required: rillml_command", .{});
        const sub = rest[0];
        if (util.eql(sub, "status") or util.eql(sub, "resolve") or util.eql(sub, "rollback")) {
            parseSub(rest[1..], &p);
            requireFlags(&p, 0);
            requireNoPositionals(&p);
        } else if (util.eql(sub, "install") or util.eql(sub, "upgrade") or util.eql(sub, "reinstall")) {
            parseSub(rest[1..], &p);
            requireFlags(&p, FLAG_PROBE | FLAG_DOWNGRADE);
            requireNoPositionals(&p);
        } else {
            usageFail("invalid choice: '{s}' (choose from status, resolve, install, upgrade, reinstall, rollback)", .{sub});
        }
        runRillml(alloc, rillml_root, sub, &p);
    }

    parseSub(rest, &p);
    const method: []const u8 = blk: {
        if (util.eql(command, "status")) {
            requireFlags(&p, 0);
            requireNoPositionals(&p);
            break :blk "health";
        } else if (util.eql(command, "health")) {
            requireFlags(&p, 0);
            requireNoPositionals(&p);
            break :blk "health";
        } else if (util.eql(command, "metrics")) {
            requireFlags(&p, 0);
            requireNoPositionals(&p);
            break :blk "metrics";
        } else if (util.eql(command, "config")) {
            requireFlags(&p, 0);
            requireNoPositionals(&p);
            break :blk "config";
        } else if (util.eql(command, "snapshot")) {
            requireFlags(&p, 0);
            requireNoPositionals(&p);
            break :blk "snapshot";
        } else if (util.eql(command, "diagnose")) {
            requireFlags(&p, 0);
            requireNoPositionals(&p);
            break :blk "diagnose";
        } else if (util.eql(command, "mode")) {
            requireFlags(&p, 0);
            requirePositionals(&p, 1, "value");
            if (!in(&MODES, p.pos[0])) usageFail("argument value: invalid choice: '{s}'", .{p.pos[0]});
            break :blk "mode";
        } else if (util.eql(command, "inspect")) {
            requireFlags(&p, 0);
            requirePositionals(&p, 1, "decision_id");
            break :blk "inspect";
        } else if (util.eql(command, "timeline")) {
            requireFlags(&p, FLAG_LIMIT);
            requireNoPositionals(&p);
            break :blk "timeline";
        } else if (util.eql(command, "feedback")) {
            requireFlags(&p, FLAG_OUTCOME | FLAG_HELPFUL | FLAG_DIAGNOSIS);
            requirePositionals(&p, 1, "decision_id");
            if (p.outcome == null) usageFail("the following arguments are required: --outcome", .{});
            if (p.helpful == null) usageFail("the following arguments are required: --helpful", .{});
            if (p.diagnosis_correct == null) usageFail("the following arguments are required: --diagnosis-correct", .{});
            break :blk "feedback";
        } else if (util.eql(command, "route-status")) {
            requireFlags(&p, 0);
            requireNoPositionals(&p);
            break :blk "routeStatus";
        } else if (util.eql(command, "route-stage")) {
            requireFlags(&p, 0);
            requirePositionals(&p, 1, "value");
            if (!in(&ROUTE_STAGES, p.pos[0])) usageFail("argument value: invalid choice: '{s}'", .{p.pos[0]});
            break :blk "routeStage";
        } else if (util.eql(command, "route-plan")) {
            requireFlags(&p, FLAG_OPERATIONS);
            requireNoPositionals(&p);
            break :blk "routePlan";
        } else if (util.eql(command, "route-approve")) {
            requireFlags(&p, FLAG_OPERATIONS);
            requirePositionals(&p, 1, "recommendation_id");
            break :blk "routeApprove";
        } else if (util.eql(command, "route-reject")) {
            requireFlags(&p, FLAG_REASON);
            requirePositionals(&p, 1, "recommendation_id");
            break :blk "routeReject";
        } else if (util.eql(command, "route-history")) {
            requireFlags(&p, 0);
            requireNoPositionals(&p);
            break :blk "routeHistory";
        } else if (util.eql(command, "auto-status")) {
            requireFlags(&p, 0);
            requireNoPositionals(&p);
            break :blk "autoStatus";
        } else if (util.eql(command, "auto-confirm")) {
            requireFlags(&p, 0);
            requireNoPositionals(&p);
            break :blk "autoConfirm";
        } else if (util.eql(command, "auto-produce")) {
            requireFlags(&p, 0);
            requireNoPositionals(&p);
            break :blk "autoProduce";
        } else if (util.eql(command, "rillml-status")) {
            requireFlags(&p, 0);
            requireNoPositionals(&p);
            break :blk "rillmlStatus";
        }
        usageFail("invalid choice: '{s}'", .{command});
    };

    var body = util.objAlloc(alloc);
    if (util.eql(command, "mode")) {
        try util.putStr(&body, "mode", p.pos[0]);
    } else if (util.eql(command, "route-stage")) {
        try util.putStr(&body, "stage", p.pos[0]);
    } else if (util.eql(command, "route-plan")) {
        try util.put(&body, "operations", try parseOperations(alloc, &p));
    } else if (util.eql(command, "route-approve")) {
        try util.putStr(&body, "recommendationId", p.pos[0]);
        try util.put(&body, "operations", try parseOperations(alloc, &p));
    } else if (util.eql(command, "route-reject")) {
        try util.putStr(&body, "recommendationId", p.pos[0]);
        try util.putStr(&body, "reasonCode", p.reason);
    } else if (util.eql(command, "route-history")) {
        try util.putInt(&body, "limit", 50);
    } else if (util.eql(command, "inspect")) {
        try util.putStr(&body, "decisionId", p.pos[0]);
    } else if (util.eql(command, "timeline")) {
        try util.putInt(&body, "limit", p.limit);
    } else if (util.eql(command, "feedback")) {
        try util.putStr(&body, "decisionId", p.pos[0]);
        try util.putStr(&body, "outcome", p.outcome.?);
        try util.putBool(&body, "helpful", p.helpful.?);
        try util.putBool(&body, "diagnosisCorrect", p.diagnosis_correct.?);
    }

    const response = callRuntime(alloc, socket_path, method, body) catch |err| unavailable(alloc, err);
    finish(alloc, response, command, json_mode);
}
