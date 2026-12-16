//! rill-xray-agent command-line client (native Zig).
//!
//! This is the executable formerly provided by `python/rill_xray_agent/cli.py`;
//! it is deliberately distinct from `main_agent.zig`, which is the privileged
//! IPC proxy daemon. The wire contract is the schemaVersion 3 Runtime envelope.
//!
//! Compatibility notes:
//!   * argparse accepts the global --socket/--json/--rillml-root BEFORE the
//!     subcommand. Those options are not inherited by subparsers.
//!   * Every IPC method carries the semantic capability mapping from cli.py.
//!   * A response is accepted only when it is a bounded, newline-terminated
//!     JSON object with the same requestId, schemaVersion 3 and a strict
//!     ok/error/result shape. Transport failures become a local envelope with
//!     requestId "local"; they are never printed as successful results.
const std = @import("std");
const lib = @import("lib.zig");
const util = lib.util;
const ipc = lib.ipc;
const linux = std.os.linux;

pub const DEFAULT_SOCKET = "/run/rill-xray-agent/runtime.sock";
pub const DEFAULT_RILLML_ROOT = "/var/lib/rill-xray-agent-rillml";
pub const CLI_DEADLINE_MS: u64 = 5000;
pub const MAX_RESPONSE_BYTES = ipc.MAX_FRAME_BYTES;

const USAGE =
    \\usage: rill-xray-agent [--socket PATH] [--json] [--rillml-root DIR] COMMAND ...
    \\
    \\commands:
    \\  status | health | metrics | config | snapshot | diagnose
    \\  inspect DECISION_ID | timeline [--limit N]
    \\  mode normal|observe-only|safe-disabled
    \\  feedback DECISION_ID --outcome resolved|not-resolved|not-applicable
    \\           --helpful BOOL --diagnosis-correct BOOL
    \\  route-status | route-stage observe|assist|auto
    \\  route-plan [--operations JSON]
    \\  route-approve RECOMMENDATION_ID [--operations JSON]
    \\  route-reject RECOMMENDATION_ID [--reason TEXT]
    \\  route-history | auto-status | auto-confirm | auto-produce
    \\  rillml-status
    \\  rillml status|resolve|install|upgrade|reinstall|rollback [options]
    \\
;

const Command = enum {
    status,
    health,
    metrics,
    config,
    snapshot,
    diagnose,
    inspect,
    timeline,
    mode,
    feedback,
    route_status,
    route_stage,
    route_plan,
    route_approve,
    route_reject,
    route_history,
    auto_status,
    auto_confirm,
    auto_produce,
    rillml_status,
    rillml,
};

fn commandName(c: Command) []const u8 {
    return switch (c) {
        .status => "status",
        .health => "health",
        .metrics => "metrics",
        .config => "config",
        .snapshot => "snapshot",
        .diagnose => "diagnose",
        .inspect => "inspect",
        .timeline => "timeline",
        .mode => "mode",
        .feedback => "feedback",
        .route_status => "route-status",
        .route_stage => "route-stage",
        .route_plan => "route-plan",
        .route_approve => "route-approve",
        .route_reject => "route-reject",
        .route_history => "route-history",
        .auto_status => "auto-status",
        .auto_confirm => "auto-confirm",
        .auto_produce => "auto-produce",
        .rillml_status => "rillml-status",
        .rillml => "rillml",
    };
}

fn parseCommandName(name: []const u8) ?Command {
    // Explicit mapping: Zig enum identifiers use underscores while the CLI
    // spelling uses hyphens.
    const names = [_]struct { name: []const u8, cmd: Command }{
        .{ .name = "status", .cmd = .status },
        .{ .name = "health", .cmd = .health },
        .{ .name = "metrics", .cmd = .metrics },
        .{ .name = "config", .cmd = .config },
        .{ .name = "snapshot", .cmd = .snapshot },
        .{ .name = "diagnose", .cmd = .diagnose },
        .{ .name = "inspect", .cmd = .inspect },
        .{ .name = "timeline", .cmd = .timeline },
        .{ .name = "mode", .cmd = .mode },
        .{ .name = "feedback", .cmd = .feedback },
        .{ .name = "route-status", .cmd = .route_status },
        .{ .name = "route-stage", .cmd = .route_stage },
        .{ .name = "route-plan", .cmd = .route_plan },
        .{ .name = "route-approve", .cmd = .route_approve },
        .{ .name = "route-reject", .cmd = .route_reject },
        .{ .name = "route-history", .cmd = .route_history },
        .{ .name = "auto-status", .cmd = .auto_status },
        .{ .name = "auto-confirm", .cmd = .auto_confirm },
        .{ .name = "auto-produce", .cmd = .auto_produce },
        .{ .name = "rillml-status", .cmd = .rillml_status },
        .{ .name = "rillml", .cmd = .rillml },
    };
    for (names) |entry| if (util.eql(name, entry.name)) return entry.cmd;
    return null;
}

fn ipcMethod(c: Command) []const u8 {
    return switch (c) {
        .status, .health => "health",
        .metrics => "metrics",
        .config => "config",
        .snapshot => "snapshot",
        .diagnose => "diagnose",
        .inspect => "inspect",
        .timeline => "timeline",
        .mode => "mode",
        .feedback => "feedback",
        .route_status => "routeStatus",
        .route_stage => "routeStage",
        .route_plan => "routePlan",
        .route_approve => "routeApprove",
        .route_reject => "routeReject",
        .route_history => "routeHistory",
        .auto_status => "autoStatus",
        .auto_confirm => "autoConfirm",
        .auto_produce => "autoProduce",
        .rillml_status => "rillmlStatus",
        .rillml => unreachable,
    };
}

fn capability(method: []const u8) []const u8 {
    const sentinel = [_][]const u8{ "status", "health", "metrics", "config", "snapshot", "timeline" };
    for (sentinel) |m| if (util.eql(method, m)) return "sentinel";
    if (util.eql(method, "diagnose")) return "doctor";
    // cli.py's ROUTE_METHODS plus its fallback are both "route". This includes
    // feedback, inspect and rillmlStatus, which are not in the sentinel/doctor
    // sets; their wire capability therefore remains "route".
    return "route";
}

const OptMatch = struct {
    /// null for `--name VALUE` (the next argv element is the value), non-null
    /// for `--name=VALUE`.
    value: ?[]const u8,
};

fn longOptionBase(arg: []const u8) []const u8 {
    if (arg.len < 3 or !std.mem.startsWith(u8, arg, "--")) return "";
    if (std.mem.indexOfScalar(u8, arg, '=')) |eq| return arg[0..eq];
    return arg;
}

fn matchesLongPrefix(base: []const u8, name: []const u8) bool {
    return base.len >= 3 and base.len <= name.len and std.mem.startsWith(u8, name, base);
}

/// argparse permits unambiguous long-option abbreviations (`--lim` for
/// `--limit`). An exact spelling always wins; otherwise two matches are a
/// usage error, e.g. `--he` between --help and --helpful.
fn ensureUnambiguous(arg: []const u8, names: []const []const u8) ParseFailure!void {
    const base = longOptionBase(arg);
    if (base.len == 0) return;
    for (names) |name| if (util.eql(base, name)) return;
    var matches: usize = 0;
    for (names) |name| if (matchesLongPrefix(base, name)) {
        matches += 1;
    };
    if (matches > 1) return usageError("ambiguous option");
}

fn matchOpt(arg: []const u8, name: []const u8) ?OptMatch {
    const base = longOptionBase(arg);
    if (!matchesLongPrefix(base, name)) return null;
    if (std.mem.indexOfScalar(u8, arg, '=')) |eq| {
        return .{ .value = arg[eq + 1 ..] };
    }
    return .{ .value = null };
}

fn optValue(args: []const [:0]const u8, index: *usize, arg: []const u8, name: []const u8) !?[]const u8 {
    const m = matchOpt(arg, name) orelse return null;
    if (m.value) |v| return v;
    if (index.* + 1 >= args.len) return error.MissingOptionValue;
    index.* += 1;
    return args[index.*];
}

fn parsePyBool(text: []const u8) bool {
    // argparse's lambda returns False for every other string; it does not
    // restrict the value to the listed true spellings.
    return std.ascii.eqlIgnoreCase(text, "1") or
        std.ascii.eqlIgnoreCase(text, "true") or
        std.ascii.eqlIgnoreCase(text, "yes");
}

fn isMode(v: []const u8) bool {
    return util.eql(v, "normal") or util.eql(v, "observe-only") or util.eql(v, "safe-disabled");
}

fn isRouteStage(v: []const u8) bool {
    return util.eql(v, "observe") or util.eql(v, "assist") or util.eql(v, "auto");
}

fn isFeedbackOutcome(v: []const u8) bool {
    return util.eql(v, "resolved") or util.eql(v, "not-resolved") or util.eql(v, "not-applicable");
}

fn isProbe(v: []const u8) bool {
    return util.eql(v, "lightweight") or util.eql(v, "handshake");
}

fn pyTruthy(v: util.Value) bool {
    return switch (v) {
        .null => false,
        .bool => |b| b,
        .integer => |i| i != 0,
        // Python bool(float('nan')) is True; only zero is falsy.
        .float => |f| f != 0.0,
        .number_string => |s| s.len > 0,
        .string => |s| s.len > 0,
        .array => |a| a.items.len > 0,
        .object => |o| o.count() > 0,
    };
}

const ParsedCommand = struct {
    cmd: Command,
    /// Owned by the invocation arena. For rillml this is the argv tail beginning
    /// with the nested command name.
    rillml_args: []const []const u8 = &.{},
    decision_id: ?[]const u8 = null,
    mode: ?[]const u8 = null,
    stage: ?[]const u8 = null,
    reason: []const u8 = "operator-rejected",
    limit: i64 = 50,
    operations: ?util.Value = null,
    outcome: ?[]const u8 = null,
    helpful: ?bool = null,
    diagnosis_correct: ?bool = null,
    json: bool = false,
};

const ParseFailure = error{
    Usage,
    MissingOptionValue,
    InvalidLimit,
    InvalidJson,
    OutOfMemory,
};

fn usageError(detail: []const u8) ParseFailure {
    std.debug.print("rill-xray-agent: error: {s}\n", .{detail});
    std.debug.print("{s}", .{USAGE});
    return error.Usage;
}

fn commandOptionNames(cmd: Command, rillml_command: ?[]const u8) []const []const u8 {
    if (cmd == .rillml) {
        const lifecycle = if (rillml_command) |n|
            util.eql(n, "install") or util.eql(n, "upgrade") or util.eql(n, "reinstall")
        else
            false;
        if (lifecycle) return &[_][]const u8{ "--help", "--probe", "--allow-downgrade" };
        return &[_][]const u8{"--help"};
    }
    return switch (cmd) {
        .timeline => &[_][]const u8{ "--help", "--limit" },
        .route_plan => &[_][]const u8{ "--help", "--operations" },
        .route_approve => &[_][]const u8{ "--help", "--operations" },
        .route_reject => &[_][]const u8{ "--help", "--reason" },
        .feedback => &[_][]const u8{ "--help", "--outcome", "--helpful", "--diagnosis-correct" },
        else => &[_][]const u8{"--help"},
    };
}

fn isHelpOption(arg: []const u8) bool {
    if (util.eql(arg, "-h")) return true;
    if (longOptionBase(arg).len != arg.len or std.mem.indexOfScalar(u8, arg, '=') != null) return false;
    return matchesLongPrefix(longOptionBase(arg), "--help");
}

fn parseCommand(a: std.mem.Allocator, args: []const [:0]const u8, start: usize, global_json: bool) ParseFailure!ParsedCommand {
    const cmd = parseCommandName(args[start]) orelse return usageError("unknown command");
    var out = ParsedCommand{ .cmd = cmd, .json = global_json };
    var positionals = std.array_list.Managed([]const u8).init(a);
    var i = start + 1;
    var positional_only = false;

    var rillml_command: ?[]const u8 = null;
    var rillml_args_start: ?usize = null;

    while (i < args.len) : (i += 1) {
        const arg: []const u8 = args[i];
        if (!positional_only and util.eql(arg, "--")) {
            positional_only = true;
            continue;
        }
        if (!positional_only and longOptionBase(arg).len > 0) {
            try ensureUnambiguous(arg, commandOptionNames(cmd, rillml_command));
        }
        if (!positional_only and isHelpOption(arg)) {
            writeAllFd(1, USAGE) catch {};
            std.process.exit(0);
        }

        if (cmd == .rillml) {
            if (rillml_command == null) {
                if (arg.len > 0 and arg[0] == '-' and !positional_only) return usageError("rillml: a subcommand is required");
                if (!util.eql(arg, "status") and !util.eql(arg, "resolve") and
                    !util.eql(arg, "install") and !util.eql(arg, "upgrade") and
                    !util.eql(arg, "reinstall") and !util.eql(arg, "rollback"))
                {
                    return usageError("rillml: unsupported subcommand");
                }
                rillml_command = arg;
                rillml_args_start = i;
                continue;
            }
            const lifecycle = util.eql(rillml_command.?, "install") or
                util.eql(rillml_command.?, "upgrade") or
                util.eql(rillml_command.?, "reinstall");
            if (!positional_only and matchOpt(arg, "--probe") != null) {
                if (!lifecycle) return usageError("--probe is only valid for install/upgrade/reinstall");
                const maybe = optValue(args, &i, arg, "--probe") catch return usageError("--probe requires a value");
                if (!isProbe(maybe.?)) return usageError("invalid --probe value");
                continue;
            }
            if (!positional_only and matchOpt(arg, "--allow-downgrade") != null) {
                if (!lifecycle) return usageError("--allow-downgrade is only valid for install/upgrade/reinstall");
                if (matchOpt(arg, "--allow-downgrade").?.value != null)
                    return usageError("--allow-downgrade does not take a value");
                continue;
            }
            if (arg.len > 0 and arg[0] == '-' and !positional_only) return usageError("rillml: unrecognized option");
            return usageError("rillml: unexpected positional argument");
        }

        if (!positional_only and matchOpt(arg, "--limit") != null) {
            if (cmd != .timeline) return usageError("--limit is only valid for timeline");
            const maybe = optValue(args, &i, arg, "--limit") catch return usageError("--limit requires a value");
            out.limit = std.fmt.parseInt(i64, maybe.?, 10) catch return usageError("invalid integer for --limit");
            continue;
        }
        if (!positional_only and matchOpt(arg, "--operations") != null) {
            if (cmd != .route_plan and cmd != .route_approve) return usageError("--operations is only valid for route-plan/route-approve");
            const maybe = optValue(args, &i, arg, "--operations") catch return usageError("--operations requires a JSON value");
            var parsed = util.parse(a, maybe.?) catch return usageError("--operations is not valid JSON");
            _ = &parsed;
            out.operations = parsed.value;
            continue;
        }
        if (!positional_only and matchOpt(arg, "--reason") != null) {
            if (cmd != .route_reject) return usageError("--reason is only valid for route-reject");
            const maybe = optValue(args, &i, arg, "--reason") catch return usageError("--reason requires a value");
            out.reason = maybe.?;
            continue;
        }
        if (!positional_only and matchOpt(arg, "--outcome") != null) {
            if (cmd != .feedback) return usageError("--outcome is only valid for feedback");
            const maybe = optValue(args, &i, arg, "--outcome") catch return usageError("--outcome requires a value");
            if (!isFeedbackOutcome(maybe.?)) return usageError("invalid --outcome value");
            out.outcome = maybe.?;
            continue;
        }
        if (!positional_only and matchOpt(arg, "--helpful") != null) {
            if (cmd != .feedback) return usageError("--helpful is only valid for feedback");
            const maybe = optValue(args, &i, arg, "--helpful") catch return usageError("--helpful requires a value");
            out.helpful = parsePyBool(maybe.?);
            continue;
        }
        if (!positional_only and matchOpt(arg, "--diagnosis-correct") != null) {
            if (cmd != .feedback) return usageError("--diagnosis-correct is only valid for feedback");
            const maybe = optValue(args, &i, arg, "--diagnosis-correct") catch return usageError("--diagnosis-correct requires a value");
            out.diagnosis_correct = parsePyBool(maybe.?);
            continue;
        }
        if (!positional_only and arg.len > 0 and arg[0] == '-') return usageError("unrecognized option");
        try positionals.append(arg);
    }

    if (cmd == .rillml) {
        const first = rillml_args_start orelse return usageError("rillml: a subcommand is required");
        // Forward the exact nested argv, beginning with the subcommand name,
        // preserving --probe/--allow-downgrade for the owning RillML API.
        var forwarded = std.array_list.Managed([]const u8).init(a);
        var k = first;
        while (k < args.len) : (k += 1) {
            const arg: []const u8 = args[k];
            // argparse consumes the `--` separator; it is not part of the
            // nested command argv handed to dispatchCli.
            if (util.eql(arg, "--")) continue;
            if (matchOpt(arg, "--probe")) |m| {
                try forwarded.append("--probe");
                if (m.value) |v| {
                    try forwarded.append(v);
                } else {
                    k += 1;
                    if (k >= args.len) return usageError("--probe requires a value");
                    try forwarded.append(args[k]);
                }
                continue;
            }
            if (matchOpt(arg, "--allow-downgrade") != null) {
                try forwarded.append("--allow-downgrade");
                continue;
            }
            try forwarded.append(arg);
        }
        out.rillml_args = try forwarded.toOwnedSlice();
        return out;
    }

    const wants_one = cmd == .inspect or cmd == .mode or cmd == .route_stage or
        cmd == .route_approve or cmd == .route_reject or cmd == .feedback;
    if (wants_one) {
        if (positionals.items.len != 1) return usageError("this command requires exactly one positional argument");
        const value = positionals.items[0];
        switch (cmd) {
            .inspect, .route_approve, .route_reject, .feedback => out.decision_id = value,
            .mode => {
                if (!isMode(value)) return usageError("invalid mode value");
                out.mode = value;
            },
            .route_stage => {
                if (!isRouteStage(value)) return usageError("invalid route stage");
                out.stage = value;
            },
            else => unreachable,
        }
    } else if (positionals.items.len != 0) {
        return usageError("this command takes no positional arguments");
    }

    if (cmd == .feedback) {
        if (out.outcome == null or out.helpful == null or out.diagnosis_correct == null) {
            return usageError("feedback requires --outcome, --helpful and --diagnosis-correct");
        }
    }
    return out;
}

fn buildBody(a: std.mem.Allocator, parsed: ParsedCommand) !util.Value {
    var body = util.objAlloc(a);
    switch (parsed.cmd) {
        .mode => try util.putStr(&body, "mode", parsed.mode.?),
        .route_stage => try util.putStr(&body, "stage", parsed.stage.?),
        .route_plan => {
            const ops = parsed.operations orelse util.arrAlloc(a);
            try util.put(&body, "operations", if (pyTruthy(ops)) ops else util.arrAlloc(a));
        },
        .route_approve => {
            try util.putStr(&body, "recommendationId", parsed.decision_id.?);
            const ops = parsed.operations orelse util.arrAlloc(a);
            try util.put(&body, "operations", if (pyTruthy(ops)) ops else util.arrAlloc(a));
        },
        .route_reject => {
            try util.putStr(&body, "recommendationId", parsed.decision_id.?);
            try util.putStr(&body, "reasonCode", parsed.reason);
        },
        .route_history => try util.putInt(&body, "limit", 50),
        .inspect => try util.putStr(&body, "decisionId", parsed.decision_id.?),
        .timeline => try util.putInt(&body, "limit", parsed.limit),
        .feedback => {
            try util.putStr(&body, "decisionId", parsed.decision_id.?);
            try util.putStr(&body, "outcome", parsed.outcome.?);
            try util.putBool(&body, "helpful", parsed.helpful.?);
            try util.putBool(&body, "diagnosisCorrect", parsed.diagnosis_correct.?);
        },
        else => {},
    }
    return body;
}

fn writeAllFd(fd: linux.fd_t, bytes: []const u8) !void {
    var off: usize = 0;
    while (off < bytes.len) {
        const rc = linux.write(fd, bytes.ptr + off, bytes.len - off);
        switch (linux.errno(rc)) {
            .SUCCESS => {
                if (rc == 0) return error.ShortWrite;
                off += rc;
            },
            .INTR => continue,
            else => return error.WriteFailed,
        }
    }
}

fn emitJson(v: util.Value, pretty: bool, stderr: bool) !void {
    const a = util.scratch();
    const text = if (pretty) try util.prettyAlloc(a, v) else try util.pyJsonDumps(a, v);
    const fd: linux.fd_t = if (stderr) 2 else 1;
    try writeAllFd(fd, text);
    try writeAllFd(fd, "\n");
}

fn localErrorBounded(a: std.mem.Allocator, code: []const u8, message: []const u8, max_message: usize) !util.Value {
    var o = util.objAlloc(a);
    try util.putInt(&o, "schemaVersion", 3);
    try util.putStr(&o, "requestId", "local");
    try util.putBool(&o, "ok", false);
    var e = util.objAlloc(a);
    try util.putStr(&e, "code", code);
    const max = @min(message.len, max_message);
    try util.putStr(&e, "message", message[0..max]);
    try util.put(&o, "error", e);
    return o;
}

fn localError(a: std.mem.Allocator, code: []const u8, message: []const u8) !util.Value {
    return localErrorBounded(a, code, message, 512);
}

fn writeRequestFrame(fd: linux.fd_t, bytes: []const u8, deadline: ipc.Deadline) !void {
    var off: usize = 0;
    while (off < bytes.len) {
        try waitEvents(fd, linux.POLL.OUT, deadline);
        const rc = linux.write(fd, bytes.ptr + off, bytes.len - off);
        switch (linux.errno(rc)) {
            .SUCCESS => {
                if (rc == 0) return error.ShortWrite;
                off += rc;
            },
            .INTR, .AGAIN => continue,
            else => return error.WriteFailed,
        }
    }
}

fn waitEvents(fd: linux.fd_t, events: i16, deadline: ipc.Deadline) !void {
    while (true) {
        const remaining = deadline.remainingMs();
        if (remaining <= 0) return error.Timeout;
        const slice: i32 = @intCast(@min(remaining, 60_000));
        var pfd = [_]linux.pollfd{.{ .fd = fd, .events = events, .revents = 0 }};
        const rc = linux.poll(&pfd, 1, slice);
        switch (linux.errno(rc)) {
            .SUCCESS => if (rc != 0) return,
            .INTR => continue,
            else => return error.PollFailed,
        }
    }
}

fn waitReadable(fd: linux.fd_t, deadline: ipc.Deadline) !void {
    try waitEvents(fd, linux.POLL.IN, deadline);
}

/// Connect under the same absolute 5s budget as writes and reads. A blocking
/// connect(2) to a full backlog could otherwise outlive the CLI deadline.
fn connectDeadline(path: []const u8, deadline: ipc.Deadline) !linux.fd_t {
    if (path.len >= @sizeOf(@FieldType(linux.sockaddr.un, "path")) - 1) return error.PathTooLong;
    const socket_rc = linux.socket(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK, 0);
    if (linux.errno(socket_rc) != .SUCCESS) return error.SocketFailed;
    const fd: linux.fd_t = @intCast(socket_rc);
    errdefer _ = linux.close(fd);

    var addr = linux.sockaddr.un{ .family = linux.AF.UNIX, .path = @splat(0) };
    @memcpy(addr.path[0..path.len], path);
    const len: linux.socklen_t = @intCast(@offsetOf(linux.sockaddr.un, "path") + path.len + 1);
    const rc = linux.connect(fd, @ptrCast(&addr), len);
    switch (linux.errno(rc)) {
        .SUCCESS => return fd,
        .INPROGRESS, .ALREADY => {},
        .INTR => {},
        else => return error.ConnectFailed,
    }
    try waitEvents(fd, linux.POLL.OUT, deadline);
    var so_error: i32 = 0;
    var optlen: linux.socklen_t = @sizeOf(i32);
    const grc = linux.getsockopt(fd, linux.SOL.SOCKET, linux.SO.ERROR, @ptrCast(&so_error), &optlen);
    if (linux.errno(grc) != .SUCCESS or optlen != @sizeOf(i32) or so_error != 0) return error.ConnectFailed;
    return fd;
}

/// Read exactly one newline-terminated response frame. EOF before the newline
/// is a short read even if the bytes received so far happen to parse as JSON.
fn readResponseFrame(a: std.mem.Allocator, fd: linux.fd_t, deadline: ipc.Deadline) ![]const u8 {
    var out = std.array_list.Managed(u8).init(a);
    var buf: [65536]u8 = undefined;
    while (true) {
        if (std.mem.indexOfScalar(u8, out.items, '\n')) |idx| {
            _ = idx;
            return out.items;
        }
        if (out.items.len > MAX_RESPONSE_BYTES) return error.ResponseTooLarge;
        try waitReadable(fd, deadline);
        const rc = linux.read(fd, &buf, buf.len);
        switch (linux.errno(rc)) {
            .SUCCESS => {},
            .INTR, .AGAIN => continue,
            else => return error.ReadFailed,
        }
        const n: usize = rc;
        if (n == 0) {
            if (out.items.len == 0) return error.EmptyResponse;
            return error.ShortResponse;
        }
        if (std.mem.indexOfScalar(u8, buf[0..n], '\n')) |nl| {
            // The bound counts the first frame's bytes INCLUDING its newline,
            // matching the Runtime receive loop. Bytes after the first newline
            // are irrelevant and do not enlarge the accepted response.
            if (out.items.len + nl + 1 > MAX_RESPONSE_BYTES) return error.ResponseTooLarge;
            try out.appendSlice(buf[0..nl]);
            return out.items;
        }
        if (out.items.len + n > MAX_RESPONSE_BYTES) return error.ResponseTooLarge;
        try out.appendSlice(buf[0..n]);
    }
}

fn responseFieldAllowed(key: []const u8) bool {
    const allowed = [_][]const u8{ "schemaVersion", "requestId", "ok", "result", "error", "method" };
    for (allowed) |name| if (util.eql(key, name)) return true;
    return false;
}

fn errorFieldAllowed(key: []const u8) bool {
    return util.eql(key, "code") or util.eql(key, "message");
}

fn validateResponse(a: std.mem.Allocator, bytes: []const u8, request_id: []const u8, method: []const u8) !util.Value {
    const parsed = util.parse(a, bytes) catch return error.InvalidResponseJson;
    const response = parsed.value;
    if (!util.isObj(response)) return error.InvalidResponse;
    var fields = response.object.iterator();
    while (fields.next()) |entry| {
        if (!responseFieldAllowed(entry.key_ptr.*)) return error.UnknownResponseField;
    }
    if (util.getInt(response, "schemaVersion") != 3) return error.InvalidSchemaVersion;
    const got_rid = util.getStr(response, "requestId") orelse return error.InvalidRequestId;
    if (!std.mem.eql(u8, got_rid, request_id)) return error.RequestIdMismatch;
    if (util.get(response, "method")) |m| {
        if (m != .string or !std.mem.eql(u8, m.string, method)) return error.MethodMismatch;
    }
    const ok = util.getBool(response, "ok") orelse return error.InvalidOkFlag;
    const has_result = util.get(response, "result") != null;
    const has_error = util.get(response, "error") != null;
    if (ok) {
        if (!has_result or has_error) return error.MissingResult;
    } else {
        if (!has_error or has_result) return error.MissingErrorEnvelope;
        const e = util.get(response, "error") orelse return error.MissingErrorEnvelope;
        if (!util.isObj(e)) return error.InvalidErrorEnvelope;
        var error_fields = e.object.iterator();
        while (error_fields.next()) |entry| {
            if (!errorFieldAllowed(entry.key_ptr.*)) return error.UnknownErrorField;
        }
        const code = util.getStr(e, "code") orelse return error.InvalidErrorEnvelope;
        if (code.len == 0) return error.InvalidErrorEnvelope;
        const message = util.getStr(e, "message") orelse return error.InvalidErrorEnvelope;
        if (message.len > 512) return error.InvalidErrorEnvelope;
    }
    return response;
}

fn requestId(a: std.mem.Allocator) ![]u8 {
    // Reuse the Runtime's UUIDv4 encoder; request identity is checked against
    // the response so a delayed answer from another request cannot be accepted.
    return lib.runtime_service.uuid4(a);
}

fn callRuntime(a: std.mem.Allocator, socket_path: []const u8, method: []const u8, body: util.Value) !util.Value {
    const rid = try requestId(a);
    var envelope = util.objAlloc(a);
    try util.putInt(&envelope, "schemaVersion", 3);
    try util.putStr(&envelope, "requestId", rid);
    try util.putStr(&envelope, "capability", capability(method));
    try util.putStr(&envelope, "method", method);
    try util.put(&envelope, "body", body);
    const wire = try util.canonicalAlloc(a, envelope);
    const framed = try std.fmt.allocPrint(a, "{s}\n", .{wire});

    // The deadline starts before connect and covers write, poll and every
    // subsequent read; a trickling peer cannot extend it indefinitely.
    const deadline = ipc.Deadline.in(CLI_DEADLINE_MS);
    const fd = try connectDeadline(socket_path, deadline);
    defer _ = linux.close(fd);
    try writeRequestFrame(fd, framed, deadline);
    const frame = try readResponseFrame(a, fd, deadline);
    return validateResponse(a, frame, rid, method);
}

fn runtimeErrorMessage(err: anyerror) []const u8 {
    return switch (err) {
        error.ConnectFailed => "cannot connect to Runtime socket",
        error.Timeout => "Runtime request deadline expired",
        error.EmptyResponse => "empty Runtime response",
        error.ShortResponse => "short Runtime response before newline",
        error.ResponseTooLarge => "Runtime response exceeds 1048576 bytes",
        error.InvalidResponseJson => "Runtime returned invalid JSON",
        error.InvalidSchemaVersion => "Runtime response schemaVersion is not 3",
        error.InvalidRequestId, error.RequestIdMismatch => "Runtime response requestId mismatch",
        error.MethodMismatch => "Runtime response method mismatch",
        error.InvalidOkFlag,
        error.InvalidResponse,
        error.MissingResult,
        error.MissingErrorEnvelope,
        error.InvalidErrorEnvelope,
        error.UnknownResponseField,
        error.UnknownErrorField,
        => "Runtime response violates the IPC envelope contract",
        error.WriteFailed, error.ShortWrite => "failed to write complete Runtime request",
        else => @errorName(err),
    };
}

fn printHumanDiagnose(a: std.mem.Allocator, result: util.Value) !void {
    var out = std.array_list.Managed(u8).init(a);
    const w = util.Buf{ .list = &out, .alloc = a };
    try w.writeAll("Status: ");
    try writePythonScalar(w, util.get(result, "status") orelse .null);
    try w.writeAll("\nSeverity: ");
    try writePythonScalar(w, util.get(result, "severity") orelse .null);
    try w.writeAll("\nConfidence: ");
    try writePythonScalar(w, util.get(result, "confidenceBand") orelse .null);
    const evidence = util.get(result, "evidence") orelse .null;
    try w.writeAll("\nEvidence: observation ");
    try writePythonScalar(w, util.get(evidence, "observationStatus") orelse .null);
    try w.writeAll(" / timeline ");
    try writePythonScalar(w, util.get(evidence, "timelineStatus") orelse .null);
    try w.writeAll("\n\nFacts:\n");
    try printStringList(w, util.get(result, "facts"));
    try w.writeAll("\nAssessment:\n");
    try printStringList(w, util.get(result, "inferences"));
    try w.writeAll("\nRecommendation:\n");
    if (util.get(result, "recommendations")) |recs| {
        if (recs == .array and recs.array.items.len > 0) {
            for (recs.array.items) |rec| {
                try w.writeAll("- ");
                try writePythonScalar(w, util.get(rec, "code") orelse .null);
                try w.writeAll(" (priority=");
                try writePythonScalar(w, util.get(rec, "priority") orelse .null);
                try w.writeAll(")\n");
            }
        } else try w.writeAll("- none\n");
    } else try w.writeAll("- none\n");
    try w.writeAll("\nLimitations:\n");
    if (util.get(result, "limitations")) |lims| {
        if (lims == .array and lims.array.items.len > 0) {
            for (lims.array.items) |item| {
                try w.writeAll("- ");
                try writePythonScalar(w, item);
                try w.writeByte('\n');
            }
        } else try w.writeAll("- none\n");
    } else try w.writeAll("- none\n");
    try w.writeAll("\nAutomatic execution:\ndisabled\n");
    try writeAllFd(1, out.items);
}

fn printStringList(w: util.Buf, value: ?util.Value) !void {
    const list = value orelse return;
    if (list != .array) return;
    for (list.array.items) |item| {
        try w.writeAll("- ");
        try writePythonScalar(w, item);
        try w.writeByte('\n');
    }
}

fn writePythonScalar(w: util.Buf, v: util.Value) !void {
    switch (v) {
        .null => try w.writeAll("None"),
        .bool => |b| try w.writeAll(if (b) "True" else "False"),
        .string => |s| try w.writeAll(s),
        .integer => |i| try w.print("{d}", .{i}),
        .float => |f| try w.print("{d}", .{f}),
        .number_string => |s| try w.writeAll(s),
        else => {
            const text = try util.pyStrAlloc(w.alloc, v);
            try w.writeAll(text);
        },
    }
}

/// Returns the manager `result` object. The RillML branch owns the actual
/// lifecycle implementation; this CLI only adapts errors to cli.py's local
/// response envelope and prints the result exactly like the Python entrypoint.
fn callRillmlDispatch(a: std.mem.Allocator, root: []const u8, args: []const []const u8) !util.Value {
    if (!@hasDecl(lib.rillml, "dispatchCli")) return error.RillmlDispatchUnavailable;
    return lib.rillml.dispatchCli(a, root, args);
}

fn rillmlErrorCode(err: anyerror) []const u8 {
    if (@hasDecl(lib.rillml, "errorCode")) return lib.rillml.errorCode(err);
    return switch (err) {
        error.RootRequired => "rootRequired",
        else => "rillmlError",
    };
}

fn rillmlErrorMessage(err: anyerror) []const u8 {
    if (@hasDecl(lib.rillml, "errorMessage")) return lib.rillml.errorMessage(err);
    return @errorName(err);
}

fn run(a: std.mem.Allocator, args: []const [:0]const u8) !u8 {
    var socket_path: []const u8 = DEFAULT_SOCKET;
    var rillml_root: []const u8 = DEFAULT_RILLML_ROOT;
    var json = false;

    // argparse global options stop at the subcommand; the subparser does not
    // inherit them, so `status --json` is a usage error just like cli.py.
    var command_index: ?usize = null;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg: []const u8 = args[i];
        if (longOptionBase(arg).len > 0) {
            const global_options = [_][]const u8{ "--help", "--socket", "--json", "--rillml-root" };
            try ensureUnambiguous(arg, &global_options);
        }
        if (util.eql(arg, "-h") or isHelpOption(arg)) {
            try writeAllFd(1, USAGE);
            return 0;
        }
        if (util.eql(arg, "--")) {
            i += 1;
            if (i >= args.len) return usageError("a command is required");
            command_index = i;
            break;
        }
        if (matchOpt(arg, "--socket") != null) {
            const value = optValue(args, &i, arg, "--socket") catch return usageError("--socket requires a path");
            socket_path = value.?;
            continue;
        }
        if (matchOpt(arg, "--rillml-root") != null) {
            const value = optValue(args, &i, arg, "--rillml-root") catch return usageError("--rillml-root requires a directory");
            rillml_root = value.?;
            continue;
        }
        if (matchOpt(arg, "--json")) |m| {
            if (m.value != null) return usageError("--json does not take a value");
            json = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--impl") or std.mem.startsWith(u8, arg, "--impl=")) {
            std.debug.print("Python implementation was removed; --impl python is no longer supported. Use the previous immutable bundle for rollback, or omit --impl for the native implementation.\n", .{});
            return 2;
        }
        if (arg.len > 0 and arg[0] == '-') return usageError("unrecognized global option");
        command_index = i;
        break;
    }
    const start = command_index orelse return usageError("a command is required");
    const parsed = parseCommand(a, args, start, json) catch |err| switch (err) {
        error.Usage => return 2,
        else => return err,
    };

    if (parsed.cmd == .rillml) {
        if (linux.geteuid() != 0) {
            const response = try localError(a, "rootRequired", "rillml lifecycle operations require root");
            try emitJson(response, true, false);
            return 1;
        }
        const result = callRillmlDispatch(a, rillml_root, parsed.rillml_args) catch |err| {
            if (err == error.RillmlDispatchUnavailable) {
                const response = try localError(a, "rillmlDispatchUnavailable", "native RillML lifecycle dispatch is not linked into this build");
                try emitJson(response, true, false);
                return 1;
            }
            // cli.py uses getattr(exc, 'code', None) or 'rillmlError' and
            // truncates the exception text to 512 characters.
            const response = try localError(a, rillmlErrorCode(err), rillmlErrorMessage(err));
            try emitJson(response, true, false);
            return 1;
        };
        // dispatchCli returns the manager result itself (not an envelope);
        // cli.py prints response['result'], i.e. this value, in both modes.
        try emitJson(result, true, false);
        return 0;
    }

    const method = ipcMethod(parsed.cmd);
    const body = try buildBody(a, parsed);
    const response = callRuntime(a, socket_path, method, body) catch |err| {
        // Transport/validation failures use the generic local-envelope path
        // (stdout); only a genuine ok:false response reaches _confirm below.
        const local = try localErrorBounded(a, "runtimeUnavailable", runtimeErrorMessage(err), 256);
        try emitJson(local, true, false);
        return 1;
    };

    if (!(util.getBool(response, "ok") orelse false)) {
        if (parsed.cmd == .feedback) {
            // _confirm() raises SystemExit(json.dumps(response, sort_keys=True)),
            // which writes compact-but-spaced JSON to stderr and exits 1.
            try emitJson(response, false, true);
        } else {
            try emitJson(response, true, false);
        }
        return 1;
    }

    const result = util.get(response, "result") orelse .null;
    if (parsed.cmd == .diagnose and !parsed.json) {
        try printHumanDiagnose(a, result);
        return 0;
    }
    if (parsed.cmd == .feedback and parsed.json) {
        // cli.py prints the full response envelope for feedback --json, but
        // only `result` for feedback without --json.
        try emitJson(response, true, false);
        return 0;
    }
    // For every non-diagnose command other than feedback --json, cli.py's two
    // result branches are identical: the result value, pretty-printed.
    try emitJson(result, true, false);
    return 0;
}

pub fn main(init: std.process.Init) !void {
    // A peer closing early must turn into a local runtimeUnavailable envelope,
    // not SIGPIPE death while writing the request or the JSON response.
    const ignore_pipe = std.posix.Sigaction{
        .handler = .{ .handler = linux.SIG.IGN },
        .mask = std.mem.zeroes(std.posix.sigset_t),
        .flags = 0,
    };
    std.posix.sigaction(std.posix.SIG.PIPE, &ignore_pipe, null);

    util.setEnviron(init.minimal.environ);
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const a = init.arena.allocator();
    const previous = util.setScratch(a);
    defer _ = util.setScratch(previous);

    const code = run(a, args) catch |err| {
        if (err == error.Usage) std.process.exit(2);
        std.debug.print("rill-xray-agent: fatal: {s}\n", .{@errorName(err)});
        std.process.exit(1);
    };
    if (code != 0) std.process.exit(code);
}
