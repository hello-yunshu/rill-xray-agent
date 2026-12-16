//! Native business rules for the Rill Xray Agent manager and verify scripts.
//!
//! This module is deliberately separate from the privileged root transaction
//! executor. It coordinates the existing root-policy helper, Runtime IPC CLI,
//! systemd and the native observer; it never applies host configuration itself.
//! Every query is fail-closed and every mode/route-stage transition keeps the
//! rollback ordering used by the reviewed shell implementation.

const std = @import("std");
const builtin = @import("builtin");
const backup = @import("backup.zig");

pub const Allocator = std.mem.Allocator;
pub const Value = std.json.Value;
const Io = std.Io;

pub const EXIT_ERROR: u8 = 1;
pub const EXIT_USAGE: u8 = 64;
pub const OBSERVATION_MAX_AGE_SECONDS: i64 = 3700;

pub const MODES = [_][]const u8{ "normal", "observe-only", "safe-disabled" };
pub const ACTIVE_MODES = [_][]const u8{ "normal", "observe-only" };
pub const ROUTE_STAGES = [_][]const u8{ "observe", "assist", "auto" };
pub const ENABLE_UNITS = [_][]const u8{
    "rill-xray-agent-runtime.service",
    "rill-xray-agent-agent.service",
    "rill-xray-agent-xray-observe.path",
    "rill-xray-agent-xray-observe.timer",
    "rill-xray-agent-auto-evaluate.path",
};
pub const DISABLE_UNITS = [_][]const u8{
    "rill-xray-agent-agent.service",
    "rill-xray-agent-xray-observe.path",
    "rill-xray-agent-xray-observe.timer",
    "rill-xray-agent-auto-evaluate.path",
};
pub const SAFE_ACTIVE_UNITS = [_][]const u8{
    "rill-xray-agent-agent.service",
    "rill-xray-agent-xray-observe.path",
    "rill-xray-agent-auto-evaluate.path",
};
pub const REQUIRED_BINARIES = [_][]const u8{
    "rill-xray-agent",
    "rill-xray-agent-runtime",
    "rill-xray-agent-agent",
    "rill-xray-agent-auto-evaluate",
    "rill-xray-agent-root-policy",
    "rill-xray-agent-apply",
    "rill-xray-agent-observer",
    "rill-xray-agent-rillml",
    "rill-xray-agent-manage",
    "rill-xray-agent-install",
};

pub const Error = error{
    InvalidJson,
    MissingField,
    InvalidValue,
    IoFailure,
    ChildFailed,
};

pub const Context = struct {
    alloc: Allocator,
    io: Io,
    env: *std.process.Environ.Map,
    arena: Allocator,

    pub fn e(self: *const Context, name: []const u8, default: []const u8) []const u8 {
        return self.env.get(name) orelse default;
    }

    pub fn flag(self: *const Context, name: []const u8) bool {
        const value = self.env.get(name) orelse return false;
        return std.mem.eql(u8, value, "1") or std.mem.eql(u8, value, "true");
    }

    pub fn home(self: *const Context) []const u8 {
        return self.e("RILL_XRAY_AGENT_HOME", "/etc/rill-xray-agent");
    }

    pub fn configPath(self: *const Context) []const u8 {
        return self.e("RILL_XRAY_AGENT_CONFIG", "/etc/rill-xray-agent/config.json");
    }

    pub fn statusPath(self: *const Context) []const u8 {
        return self.e("RILL_XRAY_AGENT_STATUS", "/var/lib/rill-xray-agent-xray/status/xray-observation.json");
    }

    pub fn cli(self: *const Context) []const u8 {
        return self.e("RILL_XRAY_AGENT_CLI", "/opt/rill-xray-agent/bin/rill-xray-agent");
    }

    pub fn rootHelper(self: *const Context) []const u8 {
        return self.e("RILL_XRAY_AGENT_ROOT_POLICY_HELPER", "/opt/rill-xray-agent/bin/rill-xray-agent-root-policy");
    }

    pub fn observer(self: *const Context) []const u8 {
        return self.e("RILL_XRAY_AGENT_OBSERVER", "/opt/rill-xray-agent/bin/rill-xray-agent-observer");
    }

    pub fn socketDir(self: *const Context) []const u8 {
        return self.e("RILL_XRAY_AGENT_SOCKET_DIR", "/run/rill-xray-agent");
    }

    pub fn releaseManifest(self: *const Context) []const u8 {
        return self.e("RILL_XRAY_AGENT_RELEASE_MANIFEST", "/opt/rill-xray-agent/share/release-capabilities.json");
    }

    pub fn noSystemd(self: *const Context) bool {
        return self.flag("RILL_XRAY_AGENT_NO_SYSTEMD");
    }
};

// --------------------------------------------------------------------- output

fn writeBytes(ctx: *Context, bytes: []const u8) void {
    std.Io.File.stdout().writeStreamingAll(ctx.io, bytes) catch {};
}

pub fn printLine(ctx: *Context, text: []const u8) void {
    writeBytes(ctx, text);
    writeBytes(ctx, "\n");
}

pub fn printFmt(ctx: *Context, comptime fmt: []const u8, args: anytype) void {
    const body = std.fmt.allocPrint(ctx.arena, fmt, args) catch return;
    printLine(ctx, body);
}

fn writeCanonicalValue(stream: *std.json.Stringify, value: Value) !void {
    switch (value) {
        .object => |map| {
            var keys = std.array_list.Managed([]const u8).init(std.heap.page_allocator);
            defer keys.deinit();
            var it = map.iterator();
            while (it.next()) |entry| try keys.append(entry.key_ptr.*);
            std.mem.sort([]const u8, keys.items, {}, struct {
                fn lessThan(_: void, a: []const u8, b: []const u8) bool {
                    return std.mem.lessThan(u8, a, b);
                }
            }.lessThan);
            try stream.beginObject();
            for (keys.items) |key| {
                try stream.objectField(key);
                try writeCanonicalValue(stream, map.get(key).?);
            }
            try stream.endObject();
        },
        .array => |items| {
            try stream.beginArray();
            for (items.items) |item| try writeCanonicalValue(stream, item);
            try stream.endArray();
        },
        else => try stream.write(value),
    }
}

fn jsonBytes(ctx: *Context, value: Value) ![]u8 {
    var out: Io.Writer.Allocating = .init(ctx.arena);
    var stream: std.json.Stringify = .{
        .writer = &out.writer,
        .options = .{ .whitespace = .minified },
    };
    try writeCanonicalValue(&stream, value);
    return out.toOwnedSlice();
}

pub fn emitJson(ctx: *Context, value: Value) !void {
    const body = try jsonBytes(ctx, value);
    writeBytes(ctx, body);
    writeBytes(ctx, "\n");
}

pub fn failJson(ctx: *Context, command: []const u8, code: []const u8) void {
    var o = object();
    putBool(&o, "ok", false) catch {};
    putStr(&o, "command", command) catch {};
    var e = object();
    putStr(&e, "code", code) catch {};
    putStr(&e, "message", "native manager contract rejected the operation") catch {};
    put(&o, "error", e) catch {};
    emitJson(ctx, o) catch {};
}

// ---------------------------------------------------------------------- json

pub fn object() Value {
    return .{ .object = .{} };
}

pub fn array() Value {
    return .{ .array = .empty };
}

pub fn put(obj: *Value, key: []const u8, value: Value) !void {
    // std.json.ObjectMap's allocator-explicit API requires the same allocator
    // used to initialize it. Objects are arena-backed for one command.
    try obj.object.put(std.heap.page_allocator, key, value);
}

pub fn putStr(obj: *Value, key: []const u8, value: []const u8) !void {
    try put(obj, key, .{ .string = value });
}

pub fn putBool(obj: *Value, key: []const u8, value: bool) !void {
    try put(obj, key, .{ .bool = value });
}

pub fn putInt(obj: *Value, key: []const u8, value: i64) !void {
    try put(obj, key, .{ .integer = value });
}

pub fn get(value: Value, key: []const u8) ?Value {
    return switch (value) {
        .object => |o| o.get(key),
        else => null,
    };
}

pub fn getStr(value: Value, key: []const u8) ?[]const u8 {
    return switch (get(value, key) orelse return null) {
        .string => |s| s,
        else => null,
    };
}

pub fn getBool(value: Value, key: []const u8) ?bool {
    return switch (get(value, key) orelse return null) {
        .bool => |b| b,
        else => null,
    };
}

pub fn getInt(value: Value, key: []const u8) ?i64 {
    return switch (get(value, key) orelse return null) {
        .integer => |i| i,
        else => null,
    };
}

pub fn resultOf(value: Value) Value {
    if (get(value, "result")) |r| return r;
    return value;
}

fn sha256Hex(bytes: []const u8, expected: []const u8) bool {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    const actual = std.fmt.bytesToHex(digest, .lower);
    return std.mem.eql(u8, &actual, expected);
}

fn parseJson(ctx: *Context, bytes: []const u8) !std.json.Parsed(Value) {
    return std.json.parseFromSlice(Value, ctx.arena, bytes, .{
        .allocate = .alloc_always,
        .duplicate_field_behavior = .@"error",
    }) catch return error.InvalidJson;
}

// ------------------------------------------------------------------- filesystem

pub fn readFile(ctx: *Context, path: []const u8, max: usize) ![]u8 {
    return Io.Dir.cwd().readFileAlloc(ctx.io, path, ctx.arena, Io.Limit.limited(max)) catch return error.IoFailure;
}

pub fn pathExists(ctx: *Context, path: []const u8) bool {
    if (path.len == 0 or path[0] != '/') return false;
    Io.Dir.accessAbsolute(ctx.io, path, .{}) catch return false;
    return true;
}

pub fn executable(ctx: *Context, path: []const u8) bool {
    if (path.len == 0 or path[0] != '/') return false;
    Io.Dir.accessAbsolute(ctx.io, path, .{ .execute = true }) catch return false;
    return true;
}

pub fn ensureConfigDir(ctx: *Context) !void {
    const parent = std.fs.path.dirname(ctx.configPath()) orelse return error.IoFailure;
    Io.Dir.cwd().createDirPath(ctx.io, parent) catch return error.IoFailure;
}

/// Durable same-directory replacement. The file is fsynced before rename and
/// its parent directory is fsynced on Linux. Existing symlinks are not followed
/// for the final component.
pub fn writeAtomic(ctx: *Context, path: []const u8, bytes: []const u8, mode: std.posix.mode_t) !void {
    const parent = std.fs.path.dirname(path) orelse ".";
    const base = std.fs.path.basename(path);
    Io.Dir.cwd().createDirPath(ctx.io, parent) catch return error.IoFailure;
    var suffix: [16]u8 = undefined;
    const now_ns = std.Io.Timestamp.now(ctx.io, .real).nanoseconds;
    var seed: u64 = @truncate(@as(u64, @intCast(now_ns)));
    for (&suffix, 0..) |*byte, i| {
        seed ^= seed << 13;
        seed ^= seed >> 7;
        seed ^= seed << 17;
        byte.* = @truncate(seed ^ (i * 197));
    }
    const token = std.fmt.bytesToHex(suffix, .lower);
    const tmp = try std.fmt.allocPrint(ctx.arena, "{s}/.{s}.manage-{s}", .{ parent, base, token });

    const file = Io.Dir.cwd().createFile(ctx.io, tmp, .{
        .read = false,
        .truncate = true,
        .exclusive = true,
        .permissions = Io.File.Permissions.fromMode(mode),
    }) catch return error.IoFailure;
    var open = true;
    errdefer if (open) file.close(ctx.io);
    file.writeStreamingAll(ctx.io, bytes) catch {
        file.close(ctx.io);
        open = false;
        Io.Dir.cwd().deleteFile(ctx.io, tmp) catch {};
        return error.IoFailure;
    };
    file.sync(ctx.io) catch {
        file.close(ctx.io);
        open = false;
        Io.Dir.cwd().deleteFile(ctx.io, tmp) catch {};
        return error.IoFailure;
    };
    file.close(ctx.io);
    open = false;
    Io.Dir.renameAbsolute(tmp, path, ctx.io) catch {
        Io.Dir.cwd().deleteFile(ctx.io, tmp) catch {};
        return error.IoFailure;
    };
    syncParentDirectory(parent);
}

fn syncParentDirectory(path: []const u8) void {
    if (builtin.os.tag != .linux) return;
    const z = std.heap.page_allocator.allocSentinel(u8, path.len, 0) catch return;
    @memcpy(z, path);
    defer std.heap.page_allocator.free(z);
    const fd = std.os.linux.openat(std.os.linux.AT.FDCWD, z, .{
        .ACCMODE = .RDONLY,
        .DIRECTORY = true,
        .CLOEXEC = true,
    }, 0);
    if (std.os.linux.errno(fd) == .SUCCESS) {
        _ = std.os.linux.fsync(@intCast(fd));
        _ = std.os.linux.close(@intCast(fd));
    }
}

pub fn loadConfig(ctx: *Context) !std.json.Parsed(Value) {
    const raw = try readFile(ctx, ctx.configPath(), 4 * 1024 * 1024);
    return parseJson(ctx, raw);
}

pub fn configInit(ctx: *Context) !void {
    ensureConfigDir(ctx) catch return error.IoFailure;
    if (pathExists(ctx, ctx.configPath())) return;
    const initial =
        \\{"schemaVersion":1,"mode":"observe-only","sentinelEnabled":true,"routeStage":"observe","routeAssistEnabled":false,"boundedAutoAllowed":false,"localOnly":true,"uploadEnabled":false,"userLevelStatistics":false}
    ;
    var body = std.array_list.Managed(u8).init(ctx.arena);
    try body.appendSlice(initial);
    try body.append('\n');
    try writeAtomic(ctx, ctx.configPath(), body.items, 0o640);
}

pub fn configGet(ctx: *Context, key: []const u8) !void {
    const parsed = try loadConfig(ctx);
    const value = get(parsed.value, key) orelse {
        printLine(ctx, "");
        return;
    };
    switch (value) {
        .bool => |b| printLine(ctx, if (b) "true" else "false"),
        .string => |s| printLine(ctx, s),
        .integer => |i| printFmt(ctx, "{d}", .{i}),
        .null => printLine(ctx, ""),
        else => return error.InvalidValue,
    }
}

pub fn configSet(ctx: *Context, key: []const u8, raw_value: []const u8) !void {
    if (key.len == 0 or std.mem.indexOfAny(u8, key, "\n\r") != null) return error.InvalidValue;
    const parsed = try loadConfig(ctx);
    if (parsed.value != .object) return error.InvalidValue;

    // Detach the parsed tree from its parser arena. parseFromSlice with
    // alloc_always owns its strings/maps in ctx.arena for this process; value
    // mutation is therefore safe until serialization completes.
    var root = parsed.value;
    const value: Value = if (std.mem.eql(u8, raw_value, "true"))
        .{ .bool = true }
    else if (std.mem.eql(u8, raw_value, "false"))
        .{ .bool = false }
    else
        .{ .string = raw_value };
    try root.object.put(parsed.arena.allocator(), key, value);

    const encoded = try jsonBytes(ctx, root);
    const with_nl = try std.fmt.allocPrint(ctx.arena, "{s}\n", .{encoded});
    try writeAtomic(ctx, ctx.configPath(), with_nl, 0o640);
}

pub fn upgradeSavedMode(ctx: *Context, path: []const u8) ![]const u8 {
    const raw = try readFile(ctx, path, 4 * 1024 * 1024);
    const parsed = try parseJson(ctx, raw);
    // Upgrade preserves the operator preference from configurations written
    // by older releases too. The legacy installer only required a valid mode;
    // schema validation belongs to verify-static, not to this read-only
    // pre-upgrade probe (current configs use schemaVersion 4).
    const mode = getStr(parsed.value, "mode") orelse return error.MissingField;
    if (!validMode(mode)) return error.InvalidValue;
    return ctx.arena.dupe(u8, mode);
}

pub fn unitExecArgs(ctx: *Context, path: []const u8) !void {
    const raw = try readFile(ctx, path, 1024 * 1024);
    var value: ?[]const u8 = null;
    var lines = std.mem.splitScalar(u8, raw, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (std.mem.startsWith(u8, trimmed, "ExecStart=")) {
            const candidate = std.mem.trim(u8, trimmed["ExecStart=".len..], " \t");
            if (candidate.len > 0) value = candidate;
        }
    }
    const exec = value orelse return error.MissingField;
    // systemd ExecStart quoting is a small shell-like grammar. Production
    // units use simple paths/arguments; reject quotes/escapes instead of
    // silently changing their meaning.
    if (std.mem.indexOfAny(u8, exec, "\"'\\")) |_| return error.InvalidValue;
    var it = std.mem.tokenizeAny(u8, exec, " \t");
    _ = it.next() orelse return error.MissingField;
    var first = true;
    while (it.next()) |arg| {
        if (!first) writeBytes(ctx, " ");
        first = false;
        writeBytes(ctx, arg);
    }
    writeBytes(ctx, "\n");
}

pub fn savedMode(ctx: *Context) ![]const u8 {
    const parsed = try loadConfig(ctx);
    const mode = getStr(parsed.value, "mode") orelse return error.MissingField;
    if (!validMode(mode)) return error.InvalidValue;
    return ctx.arena.dupe(u8, mode);
}

pub fn configSafety(ctx: *Context) !bool {
    const parsed = try loadConfig(ctx);
    return getBool(parsed.value, "routeAssistEnabled") == false and
        getBool(parsed.value, "boundedAutoAllowed") == false and
        validMode(getStr(parsed.value, "mode") orelse "");
}

pub fn validMode(mode: []const u8) bool {
    for (MODES) |candidate| if (std.mem.eql(u8, mode, candidate)) return true;
    return false;
}

fn validStage(stage: []const u8) bool {
    for (ROUTE_STAGES) |candidate| if (std.mem.eql(u8, stage, candidate)) return true;
    return false;
}

// ------------------------------------------------------------------ processes

pub const CmdResult = struct {
    code: u8,
    stdout: []u8,
    stderr: []u8,

    pub fn ok(self: CmdResult) bool {
        return self.code == 0;
    }
};

fn childEnv(ctx: *Context) !*std.process.Environ.Map {
    // The parent map is already owned by Init. Child.run only borrows it.
    return ctx.env;
}

pub fn runArgv(ctx: *Context, argv: []const []const u8, capture: bool) !CmdResult {
    if (argv.len == 0) return error.InvalidValue;
    const environ = try childEnv(ctx);
    const result = std.process.run(ctx.arena, ctx.io, .{
        .exe = .detect,
        .argv = argv,
        .environ_map = environ,
        .stdout_limit = if (capture) Io.Limit.limited(4 * 1024 * 1024) else .limited(0),
        .stderr_limit = if (capture) Io.Limit.limited(1024 * 1024) else .limited(0),
        .timeout = .{ .duration = .{ .raw = Io.Duration.fromSeconds(30), .clock = .awake } },
    }) catch return error.IoFailure;
    const code: u8 = switch (result.term) {
        .exited => |c| c,
        else => 1,
    };
    return .{ .code = code, .stdout = result.stdout, .stderr = result.stderr };
}

fn runInherited(ctx: *Context, argv: []const []const u8) bool {
    // process.run with zero output limits redirects to pipes and consumes them;
    // manager mutating commands intentionally suppress output like the old
    // shell call sites. A bounded capture is simpler and avoids deadlocks.
    const r = runArgv(ctx, argv, true) catch return false;
    return r.ok();
}

fn systemctl(ctx: *Context, args: []const []const u8) bool {
    var argv = std.array_list.Managed([]const u8).init(ctx.arena);
    argv.append("systemctl") catch return false;
    for (args) |a| argv.append(a) catch return false;
    return runInherited(ctx, argv.items);
}

fn unitActive(ctx: *Context, unit: []const u8) bool {
    if (ctx.noSystemd()) return true;
    return systemctl(ctx, &.{ "is-active", "--quiet", unit });
}

fn unitInactive(ctx: *Context, unit: []const u8) bool {
    if (ctx.noSystemd()) return true;
    return !unitActive(ctx, unit);
}

// ------------------------------------------------------------- Runtime / root

fn requestIdFor(ctx: *Context, method: []const u8) ![]const u8 {
    const nonce = std.Io.Timestamp.now(ctx.io, .real).nanoseconds;
    const counter = request_counter.fetchAdd(1, .monotonic);
    return std.fmt.allocPrint(ctx.arena, "manage-{s}-{d}-{d}", .{ method, nonce, counter });
}

var request_counter = std.atomic.Value(u32).init(0);

fn socketPathFor(ctx: *Context, method: []const u8) ![]const u8 {
    if (ctx.env.get("RILL_XRAY_AGENT_SOCKET")) |path| return path;
    const name = if (std.mem.eql(u8, method, "agent")) "agent.sock" else "runtime.sock";
    return std.fmt.allocPrint(ctx.arena, "{s}/{s}", .{ ctx.socketDir(), name });
}

pub fn ipcCall(ctx: *Context, method: []const u8, body: Value) !Value {
    const path = try socketPathFor(ctx, method);
    const address = try Io.net.UnixAddress.init(path);
    const stream = try address.connect(ctx.io);
    defer stream.close(ctx.io);

    const capability = if (std.mem.eql(u8, method, "diagnose"))
        "doctor"
    else if (std.mem.eql(u8, method, "config") or std.mem.eql(u8, method, "health"))
        "sentinel"
    else
        "route";
    const request_id = try requestIdFor(ctx, method);
    var request = object();
    try putInt(&request, "schemaVersion", 3);
    try putStr(&request, "requestId", request_id);
    try putStr(&request, "capability", capability);
    try putStr(&request, "method", method);
    try put(&request, "body", body);
    const encoded = try jsonBytes(ctx, request);
    const frame = try std.fmt.allocPrint(ctx.arena, "{s}\n", .{encoded});

    const handle = stream.socket.handle;
    const deadline: Io.Timeout = .{ .deadline = .fromNow(ctx.io, .{
        .raw = Io.Duration.fromSeconds(5),
        .clock = .awake,
    }) };
    const write_vec = [_][]const u8{frame};
    _ = ctx.io.operateTimeout(.{ .net_write = .{
        .socket_handle = handle,
        .data = &write_vec,
    } }, deadline) catch return error.IoFailure;

    var response = std.array_list.Managed(u8).init(ctx.arena);
    while (response.items.len <= 1024 * 1024) {
        var chunk: [16384]u8 = undefined;
        var read_vec = [_][]u8{&chunk};
        const result = ctx.io.operateTimeout(.{ .net_read = .{
            .socket_handle = handle,
            .data = &read_vec,
        } }, deadline) catch return error.IoFailure;
        const read_result = result.net_read catch return error.IoFailure;
        const n = read_result.data_len;
        if (n == 0) break;
        try response.appendSlice(chunk[0..n]);
        if (std.mem.indexOfScalar(u8, response.items, '\n')) |_| break;
    }
    if (response.items.len == 0 or response.items.len > 1024 * 1024) return error.InvalidValue;
    const line_end = std.mem.indexOfScalar(u8, response.items, '\n') orelse response.items.len;
    const parsed = try parseJson(ctx, response.items[0..line_end]);
    const root = parsed.value;
    if (getInt(root, "schemaVersion") != 3) return error.InvalidValue;
    if (!std.mem.eql(u8, getStr(root, "requestId") orelse "", request_id)) return error.InvalidValue;
    if (getStr(root, "method")) |response_method| {
        if (!std.mem.eql(u8, response_method, method)) return error.InvalidValue;
    }
    if (getBool(root, "ok") != true) return error.ChildFailed;
    if (get(root, "result") == null) return error.MissingField;
    return root;
}

pub fn runtimeJson(ctx: *Context, method: []const u8) !Value {
    // Explicit CLI override is the existing sandbox/differential-test ABI.
    // verify-live sets MANAGE_FORCE_IPC=1 because its contract must prove the
    // actual Runtime protocol even when a test CLI stub is present.
    if (ctx.env.get("RILL_XRAY_AGENT_CLI") != null and
        !ctx.flag("RILL_XRAY_AGENT_MANAGE_FORCE_IPC") and
        !std.mem.eql(u8, method, "autoStatus"))
    {
        const cli_method = if (std.mem.eql(u8, method, "rillmlStatus")) "rillml-status" else method;
        const r = try runArgv(ctx, &.{ ctx.cli(), "--json", cli_method }, true);
        if (!r.ok()) return error.ChildFailed;
        const parsed = try parseJson(ctx, r.stdout);
        const root = parsed.value;
        if (getBool(root, "ok")) |ok| {
            if (!ok) return error.ChildFailed;
        }
        return root;
    }
    return ipcCall(ctx, method, object());
}

pub fn runtimeForward(ctx: *Context, method: []const u8) !Value {
    if (ctx.env.get("RILL_XRAY_AGENT_CLI") != null) return runtimeJson(ctx, method);
    var body = object();
    if (std.mem.eql(u8, method, "timeline")) try putInt(&body, "limit", 50);
    return ipcCall(ctx, method, body);
}

fn runtimeMutation(ctx: *Context, method: []const u8, key: []const u8, value: []const u8) bool {
    if (ctx.env.get("RILL_XRAY_AGENT_CLI") != null) {
        const arg = if (std.mem.eql(u8, method, "mode")) "mode" else "route-stage";
        const r = runArgv(ctx, &.{ ctx.cli(), "--json", arg, value }, true) catch return false;
        return r.ok();
    }
    var body = object();
    putStr(&body, key, value) catch return false;
    _ = ipcCall(ctx, method, body) catch return false;
    return true;
}

pub fn runtimeConfig(ctx: *Context) !Value {
    const root = if (ctx.flag("RILL_XRAY_AGENT_MANAGE_FORCE_IPC"))
        try ipcCall(ctx, "config", object())
    else
        try runtimeJson(ctx, "config");
    // A CLI/IPC success envelope must be structurally real. Direct runtime
    // result objects are accepted only for isolated legacy test stubs.
    if (get(root, "result") != null) {
        if (getInt(root, "schemaVersion") != 3) return error.InvalidValue;
        if (getStr(root, "requestId") == null) return error.InvalidValue;
        if (getStr(root, "method")) |response_method| {
            if (!std.mem.eql(u8, response_method, "config")) return error.InvalidValue;
        }
        if (getBool(root, "ok") != true) return error.InvalidValue;
    }
    return resultOf(root);
}

pub fn verifyRuntimeMode(ctx: *Context, expected: []const u8) !bool {
    const root = ipcCall(ctx, "config", object()) catch return false;
    const config = resultOf(root);
    return std.mem.eql(u8, getStr(config, "mode") orelse "?", expected) and
        getBool(config, "routeAssistEnabled") == false and
        getBool(config, "boundedAutoAllowed") == false;
}

fn verifyRuntimeModeCli(ctx: *Context, expected: []const u8) !bool {
    const config = runtimeConfig(ctx) catch return false;
    return std.mem.eql(u8, getStr(config, "mode") orelse "?", expected) and
        getBool(config, "routeAssistEnabled") == false and
        getBool(config, "boundedAutoAllowed") == false;
}

fn runtimeModeForTransaction(ctx: *Context, expected: []const u8) bool {
    if (ctx.env.get("RILL_XRAY_AGENT_CLI") != null) {
        return verifyRuntimeModeCli(ctx, expected) catch false;
    }
    return verifyRuntimeMode(ctx, expected) catch false;
}

pub fn rootPolicyJson(ctx: *Context) !Value {
    if (!executable(ctx, ctx.rootHelper())) return error.IoFailure;
    const r = try runArgv(ctx, &.{ ctx.rootHelper(), "status" }, true);
    if (!r.ok()) return error.ChildFailed;
    const parsed = try parseJson(ctx, r.stdout);
    const policy = get(parsed.value, "policy") orelse return error.MissingField;
    if (!std.mem.eql(u8, getStr(policy, "mode") orelse "?", "?") and
        !validMode(getStr(policy, "mode") orelse "")) return error.InvalidValue;
    _ = getStr(policy, "routeStage") orelse return error.MissingField;
    _ = getBool(policy, "autoConfirmed") orelse return error.MissingField;
    _ = getInt(policy, "executionEpoch") orelse return error.MissingField;
    return policy;
}

pub fn rootPolicyMode(ctx: *Context) ![]const u8 {
    // An installed helper is authoritative: a corrupt/unreadable policy must
    // fail closed. Only an absent helper permits the legacy preference
    // fallback (which is never treated as authority by auto-status).
    if (executable(ctx, ctx.rootHelper())) {
        const policy = try rootPolicyJson(ctx);
        return getStr(policy, "mode") orelse error.MissingField;
    }
    const parsed = try loadConfig(ctx);
    const mode = getStr(parsed.value, "mode") orelse return error.MissingField;
    return ctx.arena.dupe(u8, mode);
}

pub fn rootPolicyField(ctx: *Context, field: []const u8) !void {
    if (std.mem.eql(u8, field, "mode")) {
        printLine(ctx, try rootPolicyMode(ctx));
    } else if (std.mem.eql(u8, field, "routeStage")) {
        printLine(ctx, try rootPolicyStage(ctx));
    } else if (rootPolicyJson(ctx)) |policy| {
        if (getStr(policy, field)) |value| {
            printLine(ctx, value);
        } else if (getBool(policy, field)) |value| {
            printLine(ctx, if (value) "true" else "false");
        } else if (getInt(policy, field)) |value| {
            printFmt(ctx, "{d}", .{value});
        } else {
            return error.MissingField;
        }
    } else |_| {
        return error.ChildFailed;
    }
}

pub fn rootPolicyStage(ctx: *Context) ![]const u8 {
    if (executable(ctx, ctx.rootHelper())) {
        const policy = try rootPolicyJson(ctx);
        return getStr(policy, "routeStage") orelse error.MissingField;
    }
    const parsed = try loadConfig(ctx);
    const stage = getStr(parsed.value, "routeStage") orelse "observe";
    return ctx.arena.dupe(u8, stage);
}

fn rootTransition(ctx: *Context, target: []const u8) bool {
    if (!executable(ctx, ctx.rootHelper())) return false;
    if (std.mem.eql(u8, target, "safe-disabled")) {
        return runInherited(ctx, &.{ ctx.rootHelper(), "safe-disable" });
    }
    if (!validMode(target)) return false;
    return runInherited(ctx, &.{ ctx.rootHelper(), "mode", target });
}

fn rootRouteStage(ctx: *Context, stage: []const u8) bool {
    if (!executable(ctx, ctx.rootHelper()) or !validStage(stage)) return false;
    return runInherited(ctx, &.{ ctx.rootHelper(), "route-stage", stage });
}

// --------------------------------------------------------------- observation

pub fn observeValid(ctx: *Context) bool {
    const raw = readFile(ctx, ctx.statusPath(), 16 * 1024 * 1024) catch return false;
    const parsed = parseJson(ctx, raw) catch return false;
    const captured = getInt(parsed.value, "capturedAtEpochSeconds") orelse return false;
    if (!freshEpoch(ctx, captured)) return false;
    if (get(parsed.value, "xrayConfig") == null or get(parsed.value, "services") == null) return false;
    return true;
}

fn freshEpoch(ctx: *Context, captured: i64) bool {
    // RILL_TEST_NOW_EPOCH_SECONDS is used only by deterministic native tests.
    var now_secs: i64 = undefined;
    if (ctx.env.get("RILL_TEST_NOW_EPOCH_SECONDS")) |v| {
        now_secs = std.fmt.parseInt(i64, v, 10) catch return false;
    } else {
        const ts = std.Io.Timestamp.now(ctx.io, .real);
        now_secs = @intCast(@divTrunc(ts.nanoseconds, std.time.ns_per_s));
    }
    return captured >= now_secs - OBSERVATION_MAX_AGE_SECONDS;
}

pub fn observeFresh(ctx: *Context) bool {
    if (!runInherited(ctx, &.{ctx.observer()})) return false;
    return observeValid(ctx);
}

// -------------------------------------------------------------- socket probe

pub fn socketConnectable(ctx: *Context, path: []const u8) bool {
    const address = Io.net.UnixAddress.init(path) catch return false;
    const stream = address.connect(ctx.io) catch return false;
    stream.close(ctx.io);
    return true;
}

// --------------------------------------------------------------------- status

pub fn statusJson(ctx: *Context) !Value {
    try configInit(ctx);
    const parsed = try loadConfig(ctx);
    const mode = getStr(parsed.value, "mode") orelse return error.MissingField;
    const stage = getStr(parsed.value, "routeStage") orelse "observe";
    const runtime_active = !ctx.noSystemd() and unitActive(ctx, "rill-xray-agent-runtime.service");
    const agent_active = !ctx.noSystemd() and unitActive(ctx, "rill-xray-agent-agent.service");
    var o = object();
    try putInt(&o, "schemaVersion", 1);
    try putBool(&o, "installed", true);
    try putStr(&o, "mode", mode);
    try putBool(&o, "runtimeActive", runtime_active);
    try putBool(&o, "agentActive", agent_active);
    try putStr(&o, "routeStage", stage);
    try putBool(&o, "routeAssistEnabled", false);
    try putBool(&o, "boundedAutoAllowed", false);
    return o;
}

pub fn statusFields(ctx: *Context) !void {
    const status = try statusJson(ctx);
    printFmt(ctx, "{s}\n{s}\n{s}\n{s}", .{
        getStr(status, "mode") orelse "",
        if (getBool(status, "runtimeActive") orelse false) "true" else "false",
        if (getBool(status, "agentActive") orelse false) "true" else "false",
        getStr(status, "routeStage") orelse "observe",
    });
}

pub fn autoStatusJson(ctx: *Context) !Value {
    try configInit(ctx);
    const cfg_parsed = try loadConfig(ctx);
    const cfg_stage = getStr(cfg_parsed.value, "routeStage") orelse "observe";
    const cfg_ba = getBool(cfg_parsed.value, "boundedAutoAllowed") orelse false;

    var rp_mode: []const u8 = "unknown";
    var rp_stage: []const u8 = "unknown";
    var rp_auto = false;
    var rp_epoch: i64 = 0;
    if (rootPolicyJson(ctx)) |policy| {
        rp_mode = getStr(policy, "mode") orelse "unknown";
        rp_stage = getStr(policy, "routeStage") orelse "unknown";
        rp_auto = getBool(policy, "autoConfirmed") orelse false;
        rp_epoch = getInt(policy, "executionEpoch") orelse 0;
    } else |_| {}

    var shadow_confirmed = false;
    var shadow_stage: []const u8 = "unknown";
    if (runtimeJson(ctx, "auto-status")) |response| {
        const shadow = resultOf(response);
        shadow_confirmed = getBool(shadow, "autoConfirmed") orelse false;
        shadow_stage = getStr(shadow, "configuredStage") orelse "unknown";
    } else |_| {}

    var ba_released = false;
    if (readFile(ctx, ctx.releaseManifest(), 4 * 1024 * 1024)) |raw| {
        if (parseJson(ctx, raw)) |parsed| {
            if (get(parsed.value, "features")) |features| {
                if (get(features, "boundedAuto")) |feature| {
                    ba_released = getBool(feature, "released") orelse false;
                }
            }
        } else |_| {}
    } else |_| {}

    const effective = std.mem.eql(u8, rp_mode, "normal") and
        std.mem.eql(u8, rp_stage, "auto") and rp_auto and ba_released;

    var o = object();
    try putInt(&o, "schemaVersion", 1);
    var auto = object();
    var configured = object();
    try putStr(&configured, "routeStage", cfg_stage);
    try putBool(&configured, "boundedAutoAllowed", cfg_ba);
    var authoritative = object();
    try putStr(&authoritative, "mode", rp_mode);
    try putStr(&authoritative, "routeStage", rp_stage);
    try putBool(&authoritative, "autoConfirmed", rp_auto);
    try putInt(&authoritative, "executionEpoch", rp_epoch);
    var shadow = object();
    try putBool(&shadow, "autoConfirmed", shadow_confirmed);
    try putStr(&shadow, "configuredStage", shadow_stage);
    try put(&auto, "configured", configured);
    try put(&auto, "rootAuthoritative", authoritative);
    try put(&auto, "shadow", shadow);
    try putBool(&auto, "effective", effective);
    try put(&o, "autoStatus", auto);
    return o;
}

// -------------------------------------------------------------- mode transaction

pub fn modeMatches(ctx: *Context, mode: []const u8) bool {
    const active = if (std.mem.eql(u8, mode, "normal") or std.mem.eql(u8, mode, "observe-only"))
        true
    else if (std.mem.eql(u8, mode, "safe-disabled"))
        false
    else
        return false;

    const configured = savedMode(ctx) catch return false;
    if (!std.mem.eql(u8, configured, mode)) return false;
    if (!runtimeModeForTransaction(ctx, mode)) return false;
    if (ctx.flag("RILL_XRAY_AGENT_VERIFY_LIVE")) {
        const ipc_root = ipcCall(ctx, "config", object()) catch return false;
        const ipc_config = resultOf(ipc_root);
        if (!std.mem.eql(u8, getStr(ipc_config, "mode") orelse "?", mode) or
            getBool(ipc_config, "routeAssistEnabled") != false or
            getBool(ipc_config, "boundedAutoAllowed") != false) return false;
    }

    if (!ctx.noSystemd()) {
        if (active) {
            for (ENABLE_UNITS) |unit| if (!unitActive(ctx, unit)) return false;
            if (!observeValid(ctx)) return false;
        } else {
            for (DISABLE_UNITS) |unit| if (unitActive(ctx, unit)) return false;
        }
    }
    return true;
}

fn enableActiveUnits(ctx: *Context) bool {
    var ok = true;
    ok = systemctl(ctx, &.{ "enable", "--now", "rill-xray-agent-runtime.service" }) and ok;
    ok = systemctl(ctx, &.{ "enable", "--now", "rill-xray-agent-agent.service" }) and ok;
    ok = systemctl(ctx, &.{ "enable", "--now", "rill-xray-agent-xray-observe.path", "rill-xray-agent-xray-observe.timer" }) and ok;
    ok = systemctl(ctx, &.{ "enable", "--now", "rill-xray-agent-auto-evaluate.path" }) and ok;
    if (!ctx.noSystemd()) {
        for (ENABLE_UNITS) |unit| if (!unitActive(ctx, unit)) {
            ok = false;
        };
    }
    return ok;
}

fn disableSafeUnits(ctx: *Context) bool {
    const ok = systemctl(ctx, &.{ "disable", "--now", "rill-xray-agent-agent.service", "rill-xray-agent-xray-observe.path", "rill-xray-agent-xray-observe.timer", "rill-xray-agent-auto-evaluate.path" });
    if (!ctx.noSystemd()) {
        for (SAFE_ACTIVE_UNITS) |unit| if (unitActive(ctx, unit)) return false;
    }
    return ok;
}

fn rollbackUnits(ctx: *Context, old: []const u8) void {
    if (std.mem.eql(u8, old, "safe-disabled")) {
        _ = systemctl(ctx, &.{ "disable", "--now", "rill-xray-agent-agent.service", "rill-xray-agent-xray-observe.path", "rill-xray-agent-xray-observe.timer", "rill-xray-agent-auto-evaluate.path" });
    } else {
        _ = systemctl(ctx, &.{ "enable", "--now", "rill-xray-agent-agent.service" });
        _ = systemctl(ctx, &.{ "enable", "--now", "rill-xray-agent-xray-observe.path", "rill-xray-agent-xray-observe.timer" });
        _ = systemctl(ctx, &.{ "enable", "--now", "rill-xray-agent-auto-evaluate.path" });
    }
}

pub fn applyMode(ctx: *Context, mode: []const u8) !u8 {
    if (!validMode(mode)) return EXIT_USAGE;
    try configInit(ctx);
    const old_owned = savedMode(ctx) catch try ctx.arena.dupe(u8, "observe-only");
    if (modeMatches(ctx, mode)) return 0;

    if (!rootTransition(ctx, mode)) return 1;

    if (!runtimeMutation(ctx, "mode", "mode", mode)) {
        _ = rootTransition(ctx, old_owned);
        return 1;
    }
    if (!runtimeModeForTransaction(ctx, mode)) {
        _ = runtimeMutation(ctx, "mode", "mode", old_owned);
        _ = rootTransition(ctx, old_owned);
        return 1;
    }

    var ok = true;
    const active = !std.mem.eql(u8, mode, "safe-disabled");
    if (active) {
        if (!enableActiveUnits(ctx)) ok = false;
        if (!observeFresh(ctx)) ok = false;
        if (!systemctl(ctx, &.{ "enable", "--now", "rill-xray-agent-auto-evaluate.path" })) ok = false;
    } else {
        if (!disableSafeUnits(ctx)) ok = false;
        if (!ctx.noSystemd()) {
            if (unitActive(ctx, "rill-xray-agent-xray-observe.path")) ok = false;
            if (unitActive(ctx, "rill-xray-agent-agent.service")) ok = false;
            if (unitActive(ctx, "rill-xray-agent-auto-evaluate.path")) ok = false;
        }
    }

    if (ok) {
        configSet(ctx, "mode", mode) catch {
            ok = false;
        };
        const committed = savedMode(ctx) catch "";
        if (!std.mem.eql(u8, committed, mode)) ok = false;
    }

    if (!ok) {
        _ = runtimeMutation(ctx, "mode", "mode", old_owned);
        _ = rootTransition(ctx, old_owned);
        rollbackUnits(ctx, old_owned);
        configSet(ctx, "mode", old_owned) catch {};
        return 1;
    }
    return 0;
}

pub fn applyRouteStage(ctx: *Context, stage: []const u8) !u8 {
    if (!validStage(stage)) return EXIT_USAGE;
    try configInit(ctx);
    const old_owned = blk: {
        const configured = loadConfig(ctx) catch break :blk try ctx.arena.dupe(u8, "observe");
        const value = getStr(configured.value, "routeStage") orelse "observe";
        break :blk try ctx.arena.dupe(u8, value);
    };
    const rp_stage = rootPolicyStage(ctx) catch |err| switch (err) {
        error.IoFailure => old_owned, // no executable helper: legacy preference fallback
        else => return 1,
    };
    if (std.mem.eql(u8, rp_stage, stage)) {
        configSet(ctx, "routeStage", stage) catch return 1;
        return 0;
    }
    if (!rootRouteStage(ctx, stage)) return 1;
    configSet(ctx, "routeStage", stage) catch {
        _ = rootRouteStage(ctx, old_owned);
        return 1;
    };
    _ = runtimeMutation(ctx, "routeStage", "stage", stage);
    return 0;
}

pub fn autoConfirm(ctx: *Context) u8 {
    const parsed = loadConfig(ctx) catch return 1;
    const stage = getStr(parsed.value, "routeStage") orelse "observe";
    if (!std.mem.eql(u8, stage, "auto")) return EXIT_USAGE;
    return if (runInherited(ctx, &.{ ctx.rootHelper(), "confirm-auto" })) 0 else 1;
}

pub fn autoRevoke(ctx: *Context) u8 {
    return if (runInherited(ctx, &.{ ctx.rootHelper(), "revoke-auto" })) 0 else 1;
}

pub fn acknowledgeFuse(ctx: *Context) u8 {
    return if (runInherited(ctx, &.{ ctx.rootHelper(), "acknowledge-fuse" })) 0 else 1;
}

// -------------------------------------------------------------- live contract

pub fn verifyLive(ctx: *Context) bool {
    ctx.env.put("RILL_XRAY_AGENT_VERIFY_LIVE", "1") catch return false;
    // Verification is read-only: a missing/corrupt config is a failure, not
    // an invitation to create defaults during the check.
    if (!(configSafety(ctx) catch false)) return false;
    const mode = savedMode(ctx) catch return false;
    if (!modeMatches(ctx, mode)) return false;

    if (ctx.socketDir().len == 0) return false;
    if (ctx.env.get("RILL_XRAY_AGENT_SOCKET_DIR") == null and ctx.noSystemd()) return true;

    const runtime_path = std.fmt.allocPrint(ctx.arena, "{s}/runtime.sock", .{ctx.socketDir()}) catch return false;
    if (!socketConnectable(ctx, runtime_path)) return false;
    const agent_path = std.fmt.allocPrint(ctx.arena, "{s}/agent.sock", .{ctx.socketDir()}) catch return false;
    if (std.mem.eql(u8, mode, "normal") or std.mem.eql(u8, mode, "observe-only")) {
        return socketConnectable(ctx, agent_path);
    }
    if (pathExists(ctx, agent_path)) {
        if (socketConnectable(ctx, agent_path)) return false;
    }
    return true;
}

// --------------------------------------------------------- static installation

fn elfIdentity(ctx: *Context, path: []const u8) bool {
    const raw = readFile(ctx, path, 32 * 1024 * 1024) catch return false;
    if (raw.len < 52 or !std.mem.eql(u8, raw[0..4], "\x7fELF")) return false;
    const class = raw[4];
    if ((class != 1 and class != 2) or raw[5] != 1 or raw[6] != 1) return false;
    const e_type = std.mem.readInt(u16, raw[16..18], .little);
    const e_machine = std.mem.readInt(u16, raw[18..20], .little);
    const e_version = std.mem.readInt(u32, raw[20..24], .little);
    if (e_type != 2 and e_type != 3) return false;
    if (e_version != 1) return false;
    if (class == 2 and raw.len < 64) return false;
    if (class == 1 and e_machine != 40) return false;
    if (class == 2 and e_machine == 40) return false;
    const expected_machine: u16 = switch (builtin.cpu.arch) {
        .x86_64 => 62,
        .aarch64 => 183,
        .arm => 40,
        else => return false,
    };
    // In DESTDIR cross-arch validation the host running manage need not match
    // the payload. The expected target is supplied by the installer.
    if (ctx.env.get("RILL_XRAY_AGENT_VERIFY_ELF_MACHINE")) |value| {
        const wanted = std.fmt.parseInt(u16, value, 10) catch return false;
        if (e_machine != wanted) return false;
    } else if (e_machine != expected_machine and ctx.env.get("DESTDIR") == null) {
        return false;
    }
    if (e_machine == 40) {
        // ELF32 e_flags lives at offset 36 (ELF64 places it at 48).
        const flags = std.mem.readInt(u32, raw[36..40], .little);
        if (flags & 0x400 == 0) return false;
    }
    const phoff: u64 = if (class == 2)
        std.mem.readInt(u64, raw[32..40], .little)
    else
        std.mem.readInt(u32, raw[28..32], .little);
    const phentsize = if (class == 2)
        std.mem.readInt(u16, raw[54..56], .little)
    else
        std.mem.readInt(u16, raw[42..44], .little);
    const phnum = if (class == 2)
        std.mem.readInt(u16, raw[56..58], .little)
    else
        std.mem.readInt(u16, raw[44..46], .little);
    const want_phentsize: u16 = if (class == 2) 56 else 32;
    const min_ehsize: u64 = if (class == 2) 64 else 52;
    if (phentsize != want_phentsize or phnum == 0 or phoff < min_ehsize) return false;
    if (phoff + @as(u64, phnum) * phentsize > raw.len) return false;
    var loads: usize = 0;
    var i: usize = 0;
    while (i < phnum) : (i += 1) {
        const off: usize = @intCast(phoff + @as(u64, i) * phentsize);
        const p_type = std.mem.readInt(u32, raw[off..][0..4], .little);
        if (p_type == 2 or p_type == 3) return false; // PT_DYNAMIC/PT_INTERP
        if (p_type == 1) loads += 1;
    }
    return loads > 0;
}

pub fn verifyStatic(ctx: *Context, root: []const u8) !bool {
    const required_scripts = [_][]const u8{
        "/etc/rill-xray-agent/scripts/rill_xray_agent_manager.sh",
        "/etc/rill-xray-agent/scripts/rill_xray_agent_verify.sh",
    };
    inline for (.{
        "/etc/systemd/system/rill-xray-agent-runtime.service",
        "/etc/systemd/system/rill-xray-agent-agent.service",
        "/etc/systemd/system/rill-xray-agent-apply.path",
        "/etc/systemd/system/rill-xray-agent-apply.service",
        "/etc/systemd/system/rill-xray-agent-auto-evaluate.path",
        "/etc/systemd/system/rill-xray-agent-auto-evaluate.service",
    }) |rel| {
        const path = try std.fmt.allocPrint(ctx.arena, "{s}{s}", .{ root, rel });
        if (!pathExists(ctx, path)) return false;
    }
    for (required_scripts) |rel| {
        const path = try std.fmt.allocPrint(ctx.arena, "{s}{s}", .{ root, rel });
        if (!pathExists(ctx, path)) return false;
    }
    const spool = try std.fmt.allocPrint(ctx.arena, "{s}/var/spool/rill-xray-agent-apply", .{root});
    if (!pathExists(ctx, spool)) return false;

    var require_elf = ctx.env.get("RILL_XRAY_AGENT_VERIFY_REQUIRE_ELF") != null;
    var implementation_files: ?Value = null;
    const implementation_path = try std.fmt.allocPrint(ctx.arena, "{s}/etc/rill-xray-agent/implementation.json", .{root});
    if (readFile(ctx, implementation_path, 1024 * 1024)) |raw| {
        if (parseJson(ctx, raw)) |record| {
            if (std.mem.eql(u8, getStr(record.value, "implementation") orelse "", "zig")) {
                require_elf = true;
                implementation_files = get(record.value, "files") orelse return false;
            }
        } else |_| {}
    } else |_| {}

    for (REQUIRED_BINARIES) |name| {
        const rel = if (std.mem.eql(u8, name, "rill-xray-agent-runtime") or
            std.mem.eql(u8, name, "rill-xray-agent-agent") or
            std.mem.eql(u8, name, "rill-xray-agent-auto-evaluate"))
            try std.fmt.allocPrint(ctx.arena, "/opt/rill-xray-agent/bin/native/{s}", .{name})
        else
            try std.fmt.allocPrint(ctx.arena, "/opt/rill-xray-agent/bin/{s}", .{name});
        var native_path = try std.fmt.allocPrint(ctx.arena, "{s}{s}", .{ root, rel });
        // The implementation record hashes the canonical bin/<name> payload.
        // Daemons are copied verbatim into bin/native for systemd; verify the
        // record against that canonical copy, not the duplicate.
        const record_path = try std.fmt.allocPrint(
            ctx.arena,
            "/opt/rill-xray-agent/bin/{s}",
            .{name},
        );
        const has_record = implementation_files != null;
        if (has_record) {
            const canonical = try std.fmt.allocPrint(ctx.arena, "{s}{s}", .{ root, record_path });
            native_path = canonical;
        }
        // FULL_ZIG: every standard entrypoint must be a native ELF. No
        // launcher or interpreter script is accepted as a substitute.
        if (!elfIdentity(ctx, native_path)) return false;
        if (implementation_files) |files| {
            const entry = get(files, name) orelse return false;
            const expected_sha = getStr(entry, "sha256") orelse return false;
            const expected_bytes = getInt(entry, "bytes") orelse return false;
            const raw = readFile(ctx, native_path, 32 * 1024 * 1024) catch return false;
            if (raw.len != expected_bytes or !sha256Hex(raw, expected_sha)) return false;
        }
    }

    const config_path = try std.fmt.allocPrint(ctx.arena, "{s}/etc/rill-xray-agent/config.json", .{root});
    if (readFile(ctx, config_path, 4 * 1024 * 1024)) |raw| {
        const parsed = parseJson(ctx, raw) catch return false;
        if (getInt(parsed.value, "schemaVersion") != 4) return false;
        if (getBool(parsed.value, "routeAssistEnabled") != false) return false;
        if (getBool(parsed.value, "boundedAutoAllowed") != false) return false;
        if (!validMode(getStr(parsed.value, "mode") orelse "")) return false;
    } else |_| {
        // Fresh DESTDIR staging installs the default config after verify in
        // the legacy installer. Require it whenever it is present, and let
        // the explicit REQUIRE_CONFIG gate make it mandatory.
        if (ctx.env.get("RILL_XRAY_AGENT_VERIFY_REQUIRE_CONFIG") != null) return false;
    }

    const release_path = try std.fmt.allocPrint(ctx.arena, "{s}/opt/rill-xray-agent/share/release-capabilities.json", .{root});
    const release_raw = readFile(ctx, release_path, 4 * 1024 * 1024) catch return false;
    const release = parseJson(ctx, release_raw) catch return false;
    if (getInt(release.value, "schemaVersion") != 1) return false;
    const features = get(release.value, "features") orelse return false;
    for ([_][]const u8{ "routeAssist", "boundedAuto" }) |name| {
        const feature = get(features, name) orelse return false;
        if (getBool(feature, "supported") != true) return false;
        if (getBool(feature, "released") != false) return false;
    }
    return true;
}

// ------------------------------------------------- host integration health

fn fakeListContains(value: ?[]const u8, needle: []const u8) bool {
    const text = value orelse return false;
    var it = std.mem.tokenizeAny(u8, text, " \t\r\n");
    while (it.next()) |item| if (std.mem.eql(u8, item, needle)) return true;
    return false;
}

fn hostUnitActive(ctx: *Context, unit: []const u8) bool {
    if (ctx.env.get("FAKE_ACTIVE")) |fake| return fakeListContains(fake, unit);
    return runInherited(ctx, &.{ "systemctl", "-q", "is-active", unit });
}

fn hostListening(ctx: *Context, port: []const u8) bool {
    if (ctx.env.get("FAKE_LISTEN")) |fake| return fakeListContains(fake, port);
    const result = runArgv(ctx, &.{ "ss", "-ltnH" }, true) catch return false;
    if (!result.ok()) return false;
    var lines = std.mem.splitScalar(u8, result.stdout, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (trimmed.len == 0) continue;
        var fields = std.mem.tokenizeAny(u8, trimmed, " \t");
        var local: ?[]const u8 = null;
        var index: usize = 0;
        while (fields.next()) |field| : (index += 1) {
            if (index == 3) local = field;
        }
        const address = local orelse continue;
        if (std.mem.endsWith(u8, address, port)) {
            const before = address[0 .. address.len - port.len];
            if (before.len == 0 or before[before.len - 1] == ':' or before[before.len - 1] == '.') return true;
        }
    }
    return false;
}

fn envOr(ctx: *Context, name: []const u8, fallback: []const u8) []const u8 {
    return ctx.env.get(name) orelse fallback;
}

pub fn hostHealth(ctx: *Context) bool {
    const cfg = ctx.env.get("RILL_XRAY_AGENT_INSTALL_CONFIG") orelse
        ctx.env.get("xray_install_config_file") orelse return false;
    const cfg_raw = readFile(ctx, cfg, 4 * 1024 * 1024) catch return false;
    const cfg_json = parseJson(ctx, cfg_raw) catch return false;

    const xray_bin = envOr(ctx, "RILL_XRAY_AGENT_XRAY_BIN", "");
    const xray_cfg = envOr(ctx, "RILL_XRAY_AGENT_XRAY_CONF", envOr(ctx, "xray_conf", ""));
    const nginx_bin = envOr(ctx, "RILL_XRAY_AGENT_NGINX_BIN", "");
    const nginx_cfg = envOr(ctx, "RILL_XRAY_AGENT_NGINX_CONF", "/usr/local/nginx/conf/nginx.conf");
    // The host integration owns its default log directory and exports
    // RILL_XRAY_AGENT_LOG_DIR. Core must not hardcode a fork-specific path.
    const logs = ctx.env.get("RILL_XRAY_AGENT_LOG_DIR") orelse return false;

    const tls = getStr(cfg_json.value, "tls") orelse "";
    const reality = getStr(cfg_json.value, "reality_add_nginx") orelse "";
    const nginx_required = std.mem.eql(u8, tls, "TLS") or std.mem.eql(u8, reality, "on");

    if (!executable(ctx, xray_bin) or !pathExists(ctx, xray_cfg)) return false;
    if (!runInherited(ctx, &.{ xray_bin, "run", "-test", "-config", xray_cfg })) return false;
    if (!hostUnitActive(ctx, "xray")) return false;

    if (getStr(cfg_json.value, "port")) |port| {
        if (port.len > 0 and !std.mem.eql(u8, port, "null") and !hostListening(ctx, port)) {
            printFmt(ctx, "Rill Xray Agent: Xray port {s} not listening", .{port});
            return false;
        }
    } else if (getInt(cfg_json.value, "port")) |port| {
        const text = std.fmt.allocPrint(ctx.arena, "{d}", .{port}) catch return false;
        if (!hostListening(ctx, text)) return false;
    }

    for ([_][]const u8{ "update_failed.mark", "restore_failed.mark", "rollback_unverified.mark" }) |mark| {
        const path = std.fmt.allocPrint(ctx.arena, "{s}/{s}", .{ logs, mark }) catch return false;
        if (pathExists(ctx, path)) return false;
    }

    if (nginx_required) {
        if (!executable(ctx, nginx_bin)) return false;
        if (!runInherited(ctx, &.{ nginx_bin, "-t", "-c", nginx_cfg })) return false;
        if (!hostUnitActive(ctx, "nginx")) return false;
        for ([_][]const u8{ "ws_port", "grpc_port", "xhttp_port" }) |key| {
            const port = if (getStr(cfg_json.value, key)) |p|
                p
            else if (getInt(cfg_json.value, key)) |n|
                (std.fmt.allocPrint(ctx.arena, "{d}", .{n}) catch return false)
            else
                continue;
            if (port.len > 0 and !std.mem.eql(u8, port, "null") and !hostListening(ctx, port)) {
                printFmt(ctx, "Rill Xray Agent: Nginx port {s} not listening", .{port});
                return false;
            }
        }
    }
    return true;
}

pub fn uninstallIntent(ctx: *Context, phase: []const u8, mode: []const u8) bool {
    if (!std.mem.eql(u8, phase, "prepared") and
        !std.mem.eql(u8, phase, "committed") and
        !std.mem.eql(u8, phase, "aborted")) return false;
    if (!std.mem.eql(u8, mode, "replace") and !std.mem.eql(u8, mode, "append")) return false;
    var state = ctx.e("RILL_XRAY_AGENT_STATE", "/var/lib/rill-xray-agent-runtime");
    if (ctx.env.get("DESTDIR")) |destdir| {
        state = std.fmt.allocPrint(ctx.arena, "{s}{s}", .{ destdir, state }) catch return false;
    }
    const dest = std.fmt.allocPrint(ctx.arena, "{s}/uninstall.intent.json", .{state}) catch return false;
    var body = std.array_list.Managed(u8).init(ctx.arena);
    if (std.mem.eql(u8, mode, "append")) {
        if (readFile(ctx, dest, 16 * 1024 * 1024)) |existing| {
            body.appendSlice(existing) catch return false;
        } else |_| {}
    }
    const seconds = if (ctx.env.get("RILL_TEST_NOW_EPOCH_SECONDS")) |v|
        std.fmt.parseInt(i64, v, 10) catch return false
    else
        @as(i64, @intCast(@divTrunc(std.Io.Timestamp.now(ctx.io, .real).nanoseconds, std.time.ns_per_s)));
    const line = std.fmt.allocPrint(ctx.arena,
        \\{{"schemaVersion":1,"intent":"uninstall","phase":"{s}","atEpochSeconds":{d}}}
    ++ "\n", .{ phase, seconds }) catch return false;
    body.appendSlice(line) catch return false;
    writeAtomic(ctx, dest, body.items, 0o640) catch return false;
    return true;
}

// ---------------------------------------------------------- candidate guard

fn lineWithoutCommentCapacity(line: []const u8) []const u8 {
    return std.mem.trim(u8, line, " \t\r");
}

fn dispatchCapability(line: []const u8, flag: []const u8, action: []const u8) bool {
    const trimmed = lineWithoutCommentCapacity(line);
    if (!std.mem.startsWith(u8, trimmed, flag)) return false;
    var rest = trimmed[flag.len..];
    rest = std.mem.trim(u8, rest, " \t");
    if (rest.len == 0 or rest[0] != ')') return false;
    rest = std.mem.trim(u8, rest[1..], " \t");
    if (!std.mem.startsWith(u8, rest, action)) return false;
    if (rest.len == action.len) return true;
    return std.ascii.isWhitespace(rest[action.len]) or rest[action.len] == ';';
}

fn candidateDispatch(bytes: []const u8, flag: []const u8, action: []const u8) bool {
    var it = std.mem.splitScalar(u8, bytes, '\n');
    while (it.next()) |line| {
        if (dispatchCapability(line, flag, action)) return true;
    }
    return false;
}

fn candidateMenu(bytes: []const u8) bool {
    var it = std.mem.splitScalar(u8, bytes, '\n');
    while (it.next()) |line| {
        const t = std.mem.trim(u8, line, " \t\r");
        if (std.mem.startsWith(u8, t, "9)") and std.mem.indexOf(u8, t, "rxa_menu") != null) return true;
    }
    return false;
}

pub fn guardStatic(ctx: *Context, candidate: []const u8) bool {
    const raw = readFile(ctx, candidate, 8 * 1024 * 1024) catch return false;
    const syntax = runArgv(ctx, &.{ "bash", "-n", candidate }, true) catch return false;
    if (!syntax.ok()) return false;

    var schema: ?u64 = null;
    var lines = std.mem.splitScalar(u8, raw, '\n');
    while (lines.next()) |line| {
        const prefix = "RILL_XRAY_AGENT_INTEGRATION_SCHEMA=";
        if (std.mem.startsWith(u8, line, prefix)) {
            schema = std.fmt.parseInt(u64, line[prefix.len..], 10) catch return false;
            break;
        }
    }
    const schema_value = schema orelse return false;
    const floor_text = ctx.e("RILL_XRAY_AGENT_INTEGRATION_SCHEMA_FLOOR", "2");
    const floor = std.fmt.parseInt(u64, floor_text, 10) catch return false;
    if (schema_value < floor) return false;

    const caps = ctx.e("RILL_XRAY_AGENT_REQUIRED_CAPABILITIES", "status verify mode safe-disable uninstall-v2 diagnose timeline");
    var cap_it = std.mem.tokenizeAny(u8, caps, " \t\r\n");
    while (cap_it.next()) |cap| {
        const flag = if (std.mem.eql(u8, cap, "status"))
            "--rill-agent-status"
        else if (std.mem.eql(u8, cap, "verify"))
            "--rill-agent-verify"
        else if (std.mem.eql(u8, cap, "mode") or std.mem.eql(u8, cap, "safe-disable"))
            "--rill-agent-safe-disable"
        else if (std.mem.eql(u8, cap, "uninstall-v2"))
            "--rill-agent-uninstall"
        else if (std.mem.eql(u8, cap, "diagnose"))
            "--rill-agent-diagnose"
        else if (std.mem.eql(u8, cap, "timeline"))
            "--rill-agent-timeline"
        else
            return false;
        const action = if (std.mem.eql(u8, cap, "status"))
            "rxa_dispatch status"
        else if (std.mem.eql(u8, cap, "verify"))
            "rxa_dispatch verify"
        else if (std.mem.eql(u8, cap, "mode") or std.mem.eql(u8, cap, "safe-disable"))
            "rxa_dispatch mode safe-disabled"
        else if (std.mem.eql(u8, cap, "uninstall-v2"))
            "rxa_dispatch uninstall"
        else
            tryDispatchAction(cap);
        if (!candidateDispatch(raw, flag, action)) return false;
    }

    if (!candidateMenu(raw)) return false;
    if (!candidateDispatch(raw, "--rill-agent-status", "rxa_dispatch")) return false;
    if (std.mem.indexOf(u8, raw, "# BEGIN RILL XRAY AGENT INTEGRATION") == null or
        std.mem.indexOf(u8, raw, "# END RILL XRAY AGENT INTEGRATION") == null) return false;
    return true;
}

pub fn capabilityPresent(ctx: *Context, candidate: []const u8, cap: []const u8) bool {
    const raw = readFile(ctx, candidate, 8 * 1024 * 1024) catch return false;
    const flag = if (std.mem.eql(u8, cap, "status"))
        "--rill-agent-status"
    else if (std.mem.eql(u8, cap, "verify"))
        "--rill-agent-verify"
    else if (std.mem.eql(u8, cap, "mode") or std.mem.eql(u8, cap, "safe-disable"))
        "--rill-agent-safe-disable"
    else if (std.mem.eql(u8, cap, "uninstall-v2"))
        "--rill-agent-uninstall"
    else if (std.mem.eql(u8, cap, "diagnose"))
        "--rill-agent-diagnose"
    else if (std.mem.eql(u8, cap, "timeline"))
        "--rill-agent-timeline"
    else
        return false;
    const action = if (std.mem.eql(u8, cap, "status"))
        "rxa_dispatch status"
    else if (std.mem.eql(u8, cap, "verify"))
        "rxa_dispatch verify"
    else if (std.mem.eql(u8, cap, "mode") or std.mem.eql(u8, cap, "safe-disable"))
        "rxa_dispatch mode safe-disabled"
    else if (std.mem.eql(u8, cap, "uninstall-v2"))
        "rxa_dispatch uninstall"
    else
        tryDispatchAction(cap);
    return candidateDispatch(raw, flag, action);
}

fn tryDispatchAction(cap: []const u8) []const u8 {
    if (std.mem.eql(u8, cap, "diagnose")) return "rxa_dispatch diagnose";
    if (std.mem.eql(u8, cap, "timeline")) return "rxa_dispatch timeline";
    return "";
}

// -------------------------------------------------------------- display fields

pub fn rillmlStatusFields(ctx: *Context, response: Value) !void {
    const root = resultOf(response);
    const supported = getBool(root, "supported") orelse false;
    const available = getBool(root, "available") orelse false;
    const reason = getStr(root, "unavailableReason") orelse "?";
    const platform = get(root, "platform") orelse object();
    const current = get(root, "current") orelse object();
    const rollback = get(root, "rollback") orelse object();
    var o = object();
    try putBool(&o, "supported", supported);
    try putBool(&o, "available", available);
    try putStr(&o, "unavailableReason", reason);
    try putStr(&o, "os", getStr(platform, "os") orelse "?");
    try putStr(&o, "arch", getStr(platform, "arch") orelse "?");
    try putStr(&o, "libc", getStr(platform, "libc") orelse "?");
    try putStr(&o, "currentVersion", getStr(current, "version") orelse "-");
    try putStr(&o, "rollbackVersion", getStr(rollback, "version") orelse "-");
    try emitJson(ctx, o);
}

pub fn rillmlText(ctx: *Context, response: Value) !void {
    const root = resultOf(response);
    const platform = get(root, "platform") orelse object();
    const current = get(root, "current") orelse object();
    const rollback = get(root, "rollback") orelse object();
    printFmt(ctx, "{s} {s} {s} {s} {s} {s} {s} {s}", .{
        if (getBool(root, "supported") orelse false) "true" else "false",
        if (getBool(root, "available") orelse false) "true" else "false",
        getStr(root, "unavailableReason") orelse "?",
        getStr(platform, "os") orelse "?",
        getStr(platform, "arch") orelse "?",
        getStr(platform, "libc") orelse "?",
        getStr(current, "version") orelse "-",
        getStr(rollback, "version") orelse "-",
    });
}

pub fn jsonField(ctx: *Context, field: []const u8, response: Value) !void {
    const root = resultOf(response);
    if (getStr(root, field)) |value| {
        printLine(ctx, value);
    } else if (getBool(root, field)) |value| {
        printLine(ctx, if (value) "true" else "false");
    } else if (getInt(root, field)) |value| {
        printFmt(ctx, "{d}", .{value});
    } else {
        return error.MissingField;
    }
}

pub fn rillmlHeaderState(ctx: *Context, response: Value) !void {
    const root = resultOf(response);
    const native = get(root, "nativeRuntime") orelse return error.MissingField;
    printLine(ctx, getStr(native, "status") orelse "?");
}

pub fn diagnosisFields(ctx: *Context, response: Value, health_only: bool) !void {
    const root = resultOf(response);
    const code = getStr(root, "diagnosisCode") orelse return error.MissingField;
    if (health_only) {
        printLine(ctx, code);
        return;
    }
    const confidence = getStr(root, "confidenceBand") orelse "unknown";
    const can_apply = getBool(root, "canApply") orelse false;
    printFmt(ctx, "{s}\n{s}\n{s}", .{ code, confidence, if (can_apply) "true" else "false" });
}

// --------------------------------------------------------------------- jq shim

/// Minimal read-only jq compatibility used only by the isolated candidate
/// probe. It supports the two forms present in the host integration block:
/// `jq -c . FILE` and `jq -r .path [--arg k v] FILE`.
pub fn jqCompat(ctx: *Context, args: []const []const u8) !u8 {
    var filter: ?[]const u8 = null;
    var file: ?[]const u8 = null;
    var arg_name: ?[]const u8 = null;
    var arg_value: ?[]const u8 = null;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--arg")) {
            if (i + 2 >= args.len) return EXIT_USAGE;
            arg_name = args[i + 1];
            arg_value = args[i + 2];
            i += 2;
        } else if (std.mem.startsWith(u8, a, "-")) {
            continue;
        } else if (filter == null) {
            filter = a;
        } else if (file == null) {
            file = a;
        }
    }
    const f = filter orelse return EXIT_USAGE;
    var parsed: std.json.Parsed(Value) = undefined;
    if (file) |path| {
        const raw = readFile(ctx, path, 16 * 1024 * 1024) catch return 1;
        parsed = parseJson(ctx, raw) catch return 1;
    } else {
        var input = std.array_list.Managed(u8).init(ctx.arena);
        var buf: [16384]u8 = undefined;
        while (true) {
            var iovecs = [_][]u8{&buf};
            const n = std.Io.File.stdin().readStreaming(ctx.io, &iovecs) catch return 1;
            if (n == 0) break;
            try input.appendSlice(buf[0..n]);
            if (input.items.len > 16 * 1024 * 1024) return 1;
        }
        parsed = parseJson(ctx, input.items) catch return 1;
    }
    var value = parsed.value;
    if (!std.mem.eql(u8, f, ".")) {
        var name = f;
        if (std.mem.startsWith(u8, name, ".")) name = name[1..];
        if (std.mem.indexOfScalar(u8, name, '|')) |pos| name = name[0..pos];
        if (std.mem.indexOfScalar(u8, name, '/')) |pos| name = name[0..pos];
        name = std.mem.trim(u8, name, " \t\"");
        if (std.mem.startsWith(u8, name, "[$") and std.mem.endsWith(u8, name, "]")) {
            const key = name[2 .. name.len - 1];
            if (arg_name != null and std.mem.eql(u8, key, arg_name.?)) name = arg_value.?;
        }
        value = get(value, name) orelse {
            printLine(ctx, "");
            return 0;
        };
    }
    switch (value) {
        .string => |s| printLine(ctx, s),
        .bool => |b| printLine(ctx, if (b) "true" else "false"),
        .integer => |n| printFmt(ctx, "{d}", .{n}),
        .null => printLine(ctx, "null"),
        else => {
            const encoded = try jsonBytes(ctx, value);
            printLine(ctx, encoded);
        },
    }
    return 0;
}

// --------------------------------------------------------------------- dispatch

pub fn usage(ctx: *Context) void {
    printLine(ctx,
        \\usage: rill-xray-agent-manage COMMAND [ARGS]
        \\
        \\config-get KEY | config-set KEY VALUE | config-init | config-safety
        \\observe-valid | observe-fresh | socket-connect PATH
        \\runtime-mode EXPECTED | mode-matches MODE | apply-mode MODE
        \\route-stage STAGE | auto-confirm | auto-revoke | fuse-ack
        \\status-json | status-fields | auto-status
        \\verify-live | verify-static [ROOT]
        \\rillml-fields JSON | rillml-text JSON | rillml-header JSON
        \\json-field FIELD JSON | diagnosis-fields JSON [--health]
        \\root-policy-field FIELD | root-policy-sync-mode MODE
        \\capability-present FILE CAP | guard-static FILE | host-health
        \\uninstall-intent PHASE append|replace
        \\upgrade-saved-mode FILE | unit-exec-args FILE | runtime-forward METHOD
        \\backup-create OUT SOURCE_LABEL=ROOT [SOURCE_LABEL=ROOT ...] [--now EPOCH]
        \\backup-verify ARCHIVE | backup-restore ARCHIVE TARGET [--force]
        \\jq [JQ-ARGS] (restricted candidate-probe compatibility)
        \\
    );
}

pub fn dispatch(ctx: *Context, args: []const []const u8) !u8 {
    if (args.len == 0) {
        usage(ctx);
        return EXIT_USAGE;
    }
    const command = args[0];
    const rest = args[1..];
    if (std.mem.eql(u8, command, "upgrade-saved-mode")) {
        if (rest.len != 1) return EXIT_USAGE;
        const mode = upgradeSavedMode(ctx, rest[0]) catch return 1;
        printLine(ctx, mode);
        return 0;
    }
    if (std.mem.eql(u8, command, "unit-exec-args")) {
        if (rest.len != 1) return EXIT_USAGE;
        unitExecArgs(ctx, rest[0]) catch return 1;
        return 0;
    }
    if (std.mem.eql(u8, command, "config-get")) {
        if (rest.len != 1) return EXIT_USAGE;
        configGet(ctx, rest[0]) catch return 1;
        return 0;
    }
    if (std.mem.eql(u8, command, "config-set")) {
        if (rest.len != 2) return EXIT_USAGE;
        configSet(ctx, rest[0], rest[1]) catch return 1;
        return 0;
    }
    if (std.mem.eql(u8, command, "config-init")) {
        configInit(ctx) catch return 1;
        return 0;
    }
    if (std.mem.eql(u8, command, "config-safety")) {
        return if (configSafety(ctx) catch false) 0 else 1;
    }
    if (std.mem.eql(u8, command, "observe-valid")) return if (observeValid(ctx)) 0 else 1;
    if (std.mem.eql(u8, command, "observe-fresh")) return if (observeFresh(ctx)) 0 else 1;
    if (std.mem.eql(u8, command, "socket-connect")) {
        if (rest.len != 1) return EXIT_USAGE;
        return if (socketConnectable(ctx, rest[0])) 0 else 1;
    }
    if (std.mem.eql(u8, command, "runtime-forward")) {
        if (rest.len != 1) return EXIT_USAGE;
        const value = runtimeForward(ctx, rest[0]) catch return 1;
        try emitJson(ctx, resultOf(value));
        return 0;
    }
    if (std.mem.eql(u8, command, "runtime-mode")) {
        if (rest.len != 1) return EXIT_USAGE;
        return if (verifyRuntimeMode(ctx, rest[0]) catch false) 0 else 1;
    }
    if (std.mem.eql(u8, command, "mode-matches")) {
        if (rest.len != 1) return EXIT_USAGE;
        if (!validMode(rest[0])) return EXIT_USAGE;
        return if (modeMatches(ctx, rest[0])) 0 else 1;
    }
    if (std.mem.eql(u8, command, "apply-mode")) {
        if (rest.len != 1) return EXIT_USAGE;
        return applyMode(ctx, rest[0]) catch 1;
    }
    if (std.mem.eql(u8, command, "root-policy-field")) {
        if (rest.len != 1) return EXIT_USAGE;
        rootPolicyField(ctx, rest[0]) catch return 1;
        return 0;
    }
    if (std.mem.eql(u8, command, "root-policy-sync-mode")) {
        if (rest.len != 1 or !validMode(rest[0])) return EXIT_USAGE;
        return if (rootTransition(ctx, rest[0])) 0 else 1;
    }
    if (std.mem.eql(u8, command, "capability-present")) {
        if (rest.len != 2) return EXIT_USAGE;
        return if (capabilityPresent(ctx, rest[0], rest[1])) 0 else 1;
    }
    if (std.mem.eql(u8, command, "route-stage")) {
        if (rest.len != 1) return EXIT_USAGE;
        return applyRouteStage(ctx, rest[0]) catch 1;
    }
    if (std.mem.eql(u8, command, "auto-confirm")) return autoConfirm(ctx);
    if (std.mem.eql(u8, command, "auto-revoke")) return autoRevoke(ctx);
    if (std.mem.eql(u8, command, "fuse-ack")) return acknowledgeFuse(ctx);
    if (std.mem.eql(u8, command, "status-json")) {
        const value = statusJson(ctx) catch return 1;
        try emitJson(ctx, value);
        return 0;
    }
    if (std.mem.eql(u8, command, "status-fields")) {
        statusFields(ctx) catch return 1;
        return 0;
    }
    if (std.mem.eql(u8, command, "auto-status")) {
        const value = autoStatusJson(ctx) catch return 1;
        try emitJson(ctx, value);
        return 0;
    }
    if (std.mem.eql(u8, command, "verify-live")) return if (verifyLive(ctx)) 0 else 1;
    if (std.mem.eql(u8, command, "verify-static")) {
        const root = if (rest.len == 1) rest[0] else (ctx.env.get("DESTDIR") orelse "");
        return if (verifyStatic(ctx, root) catch false) 0 else 1;
    }
    if (std.mem.eql(u8, command, "json-field")) {
        if (rest.len != 2) return EXIT_USAGE;
        const parsed = parseJson(ctx, rest[1]) catch return 1;
        jsonField(ctx, rest[0], parsed.value) catch return 1;
        return 0;
    }
    if (std.mem.eql(u8, command, "rillml-fields") or
        std.mem.eql(u8, command, "rillml-text") or
        std.mem.eql(u8, command, "rillml-header") or
        std.mem.eql(u8, command, "diagnosis-fields"))
    {
        if (rest.len < 1) return EXIT_USAGE;
        const parsed = parseJson(ctx, rest[0]) catch return 1;
        if (std.mem.eql(u8, command, "rillml-fields")) {
            rillmlStatusFields(ctx, parsed.value) catch return 1;
        } else if (std.mem.eql(u8, command, "rillml-text")) {
            rillmlText(ctx, parsed.value) catch return 1;
        } else if (std.mem.eql(u8, command, "rillml-header")) {
            rillmlHeaderState(ctx, parsed.value) catch return 1;
        } else {
            const health = rest.len == 2 and std.mem.eql(u8, rest[1], "--health");
            diagnosisFields(ctx, parsed.value, health) catch return 1;
        }
        return 0;
    }
    if (std.mem.eql(u8, command, "host-health")) return if (hostHealth(ctx)) 0 else 1;
    if (std.mem.eql(u8, command, "uninstall-intent")) {
        if (rest.len != 2) return EXIT_USAGE;
        return if (uninstallIntent(ctx, rest[0], rest[1])) 0 else 1;
    }
    if (std.mem.eql(u8, command, "guard-static")) {
        if (rest.len != 1) return EXIT_USAGE;
        return if (guardStatic(ctx, rest[0])) 0 else 1;
    }
    if (std.mem.eql(u8, command, "backup-create") or
        std.mem.eql(u8, command, "backup-verify") or
        std.mem.eql(u8, command, "backup-restore"))
    {
        return dispatchBackup(ctx, command, rest);
    }
    if (std.mem.eql(u8, command, "jq")) return jqCompat(ctx, rest);
    usage(ctx);
    return EXIT_USAGE;
}

fn backupSuccess(ctx: *Context, command: []const u8, manifest: Value) !u8 {
    var out = object();
    try putBool(&out, "ok", true);
    try putStr(&out, "command", command);
    try put(&out, "manifest", manifest);
    try emitJson(ctx, out);
    return 0;
}

fn backupFailure(ctx: *Context, command: []const u8, err: anyerror) u8 {
    var out = object();
    putBool(&out, "ok", false) catch {};
    putStr(&out, "command", command) catch {};
    var detail = object();
    putStr(&detail, "code", @errorName(err)) catch {};
    putStr(&detail, "message", "native state backup operation rejected the archive, paths, or I/O") catch {};
    put(&out, "error", .{ .object = detail.object }) catch {};
    emitJson(ctx, out) catch {};
    return 1;
}

fn backupUsage(ctx: *Context, command: []const u8) u8 {
    var out = object();
    putBool(&out, "ok", false) catch {};
    putStr(&out, "command", command) catch {};
    var detail = object();
    putStr(&detail, "code", "InvalidUsage") catch {};
    putStr(&detail, "message", "see rill-xray-agent-manage usage for backup-create/verify/restore arguments") catch {};
    put(&out, "error", .{ .object = detail.object }) catch {};
    emitJson(ctx, out) catch {};
    return EXIT_USAGE;
}

fn dispatchBackup(ctx: *Context, command: []const u8, rest: []const []const u8) u8 {
    if (std.mem.eql(u8, command, "backup-verify")) {
        if (rest.len != 1) return backupUsage(ctx, command);
        const manifest = backup.verify(ctx.arena, rest[0]) catch |err| return backupFailure(ctx, command, err);
        return backupSuccess(ctx, command, manifest) catch |err| backupFailure(ctx, command, err);
    }

    if (std.mem.eql(u8, command, "backup-restore")) {
        var force = false;
        if (rest.len == 3 and std.mem.eql(u8, rest[2], "--force")) {
            force = true;
        } else if (rest.len != 2) {
            return backupUsage(ctx, command);
        }
        const manifest = backup.restore(ctx.arena, rest[0], rest[1], force) catch |err| return backupFailure(ctx, command, err);
        return backupSuccess(ctx, command, manifest) catch |err| backupFailure(ctx, command, err);
    }

    var now: i64 = @intCast(@divTrunc(std.Io.Timestamp.now(ctx.io, .real).nanoseconds, std.time.ns_per_s));
    var source_args = std.array_list.Managed([]const u8).init(ctx.arena);
    defer source_args.deinit();
    var i: usize = 0;
    var saw_now = false;
    while (i < rest.len) : (i += 1) {
        if (std.mem.eql(u8, rest[i], "--now")) {
            if (saw_now or i + 1 >= rest.len) {
                return backupUsage(ctx, command);
            }
            saw_now = true;
            i += 1;
            now = std.fmt.parseInt(i64, rest[i], 10) catch {
                return backupUsage(ctx, command);
            };
            continue;
        }
        source_args.append(rest[i]) catch return backupFailure(ctx, command, error.OutOfMemory);
    }
    if (source_args.items.len < 2) return backupUsage(ctx, command);
    const out = source_args.items[0];
    const source_count = source_args.items.len - 1;
    const sources = ctx.arena.alloc(backup.Source, source_count) catch
        return backupFailure(ctx, command, error.OutOfMemory);
    for (source_args.items[1..], 0..) |argument, index| {
        const equals = std.mem.indexOfScalar(u8, argument, '=') orelse {
            return backupUsage(ctx, command);
        };
        sources[index] = .{ .label = argument[0..equals], .root = argument[equals + 1 ..] };
    }
    const manifest = backup.create(ctx.arena, out, sources, now) catch |err| return backupFailure(ctx, command, err);
    return backupSuccess(ctx, command, manifest) catch |err| backupFailure(ctx, command, err);
}

// ----------------------------------------------------------------------- tests

test "mode and route-stage validation keeps the three-mode contract" {
    try std.testing.expect(validMode("normal"));
    try std.testing.expect(validMode("observe-only"));
    try std.testing.expect(validMode("safe-disabled"));
    try std.testing.expect(!validMode(""));
    try std.testing.expect(!validMode("bogus"));
    try std.testing.expect(validStage("observe"));
    try std.testing.expect(validStage("assist"));
    try std.testing.expect(validStage("auto"));
    try std.testing.expect(!validStage("disabled"));
}

test "observation age boundary is 3700 seconds" {
    try std.testing.expectEqual(@as(i64, 3700), OBSERVATION_MAX_AGE_SECONDS);
}
