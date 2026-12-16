//! Native root observer: safe host summaries, fixed-command validation,
//! secret-free topology projection and crash-safe observer transitions.
//!
//! The on-disk JSON and digest rules mirror the Python reference modules:
//! events.py, event_journal.py, observer_transition.py, route_topology.py and
//! the original rill_xray_agent_observe.py collector. Only safe metadata is
//! ever persisted or printed.
const std = @import("std");
const builtin = @import("builtin");
const util = @import("util.zig");
const fs = @import("fsutil.zig");
const route = @import("route.zig");
const journal_mod = @import("journal.zig");

const linux = std.os.linux;
const Allocator = std.mem.Allocator;

pub const CHECKPOINT_NAME = "pending-observation-transition.json";
pub const CHECKPOINT_SCHEMA_VERSION = 2;
pub const SEGMENT_BYTES = 512 * 1024;
pub const TOTAL_BYTES = 4 * 1024 * 1024;
pub const LOCK_TIMEOUT_MS = 60_000;

const HEX = "0123456789abcdef";

pub const ObserverError = error{
    UnsafeCheckpoint,
    Conflict,
    LockTimeout,
    UnsafeTree,
    InvalidObservation,
    InjectedFault,
    Io,
    OutOfMemory,
};

/// Explicit test-only crash point. Production entrypoints always pass null;
/// there is deliberately no environment variable or CLI bypass.
fn checkFault(fault: ?[]const u8, point: []const u8) ObserverError!void {
    if (fault) |wanted| if (util.eql(wanted, point)) return ObserverError.InjectedFault;
}

// ---------------------------------------------------------------------------
// Small JSON/Python compatibility helpers
// ---------------------------------------------------------------------------

fn objectGet(v: ?util.Value, key: []const u8) ?util.Value {
    if (v) |value| return util.get(value, key);
    return null;
}

/// Python truthiness for the values that can occur in observations.
fn truthy(v: ?util.Value) bool {
    const value = v orelse return false;
    return switch (value) {
        .null => false,
        .bool => |b| b,
        .integer => |i| i != 0,
        .float => |f| f != 0,
        .number_string => |s| s.len > 0 and !util.eql(s, "0"),
        .string => |s| s.len > 0,
        .array => |a| a.items.len > 0,
        .object => |o| o.count() > 0,
    };
}

fn isHex64(s: []const u8) bool {
    if (s.len != 64) return false;
    for (s) |c| if (std.ascii.toLower(c) != c or std.mem.indexOfScalar(u8, HEX, c) == null) return false;
    return true;
}

fn decodeHex32(hex: []const u8) ![32]u8 {
    var out: [32]u8 = undefined;
    for (0..32) |i| {
        const hi = std.mem.indexOfScalar(u8, HEX, hex[i * 2]) orelse return error.InvalidHex;
        const lo = std.mem.indexOfScalar(u8, HEX, hex[i * 2 + 1]) orelse return error.InvalidHex;
        out[i] = @intCast((hi << 4) | lo);
    }
    return out;
}

fn cloneValue(alloc: Allocator, v: util.Value) !util.Value {
    return util.clone(alloc, v);
}

// ---------------------------------------------------------------------------
// Safe config-tree summary
// ---------------------------------------------------------------------------

fn unsafeSummary() util.Value {
    var o = util.objAlloc(util.scratch());
    util.putBool(&o, "present", true) catch {};
    util.putBool(&o, "safe", false) catch {};
    return o;
}

fn absentSummary() util.Value {
    var o = util.objAlloc(util.scratch());
    util.putBool(&o, "present", false) catch {};
    return o;
}

const FileRecord = struct {
    rel: []const u8,
    sha_hex: [64]u8,
};

fn openChildNoFollow(dir_fd: linux.fd_t, name: []const u8) !fs.Fd {
    var buf: [4096]u8 = undefined;
    if (name.len + 1 > buf.len) return ObserverError.UnsafeTree;
    @memcpy(buf[0..name.len], name);
    buf[name.len] = 0;
    const z: [*:0]const u8 = @ptrCast(&buf);
    const rc = linux.openat(dir_fd, z, .{
        .ACCMODE = .RDONLY,
        .NOFOLLOW = true,
        .NONBLOCK = true, // never block opening a FIFO; fstat rejects it
        .CLOEXEC = true,
    }, 0);
    switch (linux.errno(rc)) {
        .SUCCESS => return .{ .fd = @intCast(rc) },
        else => return ObserverError.UnsafeTree,
    }
}

fn walkConfigTree(alloc: Allocator, dir_fd: linux.fd_t, rel_prefix: []const u8, records: *std.array_list.Managed(FileRecord), depth: usize) !void {
    if (depth > 128) return ObserverError.UnsafeTree;
    const dir = fs.Dir{ .fd = dir_fd };
    const names = try dir.listNames(alloc);
    for (names) |name| {
        const child = try openChildNoFollow(dir_fd, name);
        defer child.close();
        const st = fs.fdStat(child) catch return ObserverError.UnsafeTree;
        // Python encodes relative path strings as UTF-8 (surrogate escapes
        // from undecodable Unix names can raise and fail the summary closed).
        if (!std.unicode.utf8ValidateSlice(name)) return ObserverError.UnsafeTree;
        const rel = if (rel_prefix.len == 0)
            try alloc.dupe(u8, name)
        else
            try std.fmt.allocPrint(alloc, "{s}/{s}", .{ rel_prefix, name });
        if (linux.S.ISREG(st.mode)) {
            const digest = fs.fdSha256(child) catch return ObserverError.UnsafeTree;
            try records.append(.{ .rel = rel, .sha_hex = digest });
        } else if (linux.S.ISDIR(st.mode)) {
            try walkConfigTree(alloc, child.fd, rel, records, depth + 1);
        } else {
            return ObserverError.UnsafeTree;
        }
    }
}

/// Equivalent to observe.py summary(): absent has only `present:false`; an
/// unsafe member collapses to exactly `{present:true,safe:false}`. Directory
/// hashing sorts files by their POSIX relative path and feeds rel + NUL + the
/// 32 raw digest bytes (matching bytes.fromhex in Python).
pub fn summarizePath(alloc: Allocator, path: []const u8) !util.Value {
    return summaryFallible(alloc, path) catch |err| switch (err) {
        // A directory walk reports any nested unreadable/unsafe member as the
        // safe {present:true,safe:false} summary. A top-level regular file
        // read/hash error is NOT swallowed: the Python observer fails there.
        ObserverError.UnsafeTree => unsafeSummary(),
        else => return err,
    };
}

fn summaryFallible(alloc: Allocator, path: []const u8) !util.Value {
    const st = try fs.statTry(path) orelse return absentSummary();
    if (linux.S.ISLNK(st.mode)) return unsafeSummary();
    if (linux.S.ISREG(st.mode)) {
        const f = try fs.openReadNoFollow(path);
        defer f.close();
        const fst = try fs.fdStat(f);
        const digest = try fs.fdSha256(f);
        var o = util.objAlloc(alloc);
        try util.putBool(&o, "present", true);
        try util.putBool(&o, "safe", true);
        try util.putStr(&o, "sha256", try alloc.dupe(u8, &digest));
        try util.putInt(&o, "size", @intCast(fst.size));
        return o;
    }
    if (!linux.S.ISDIR(st.mode)) return unsafeSummary();

    var records = std.array_list.Managed(FileRecord).init(alloc);
    const tree_dir = fs.openDirNoFollow(path) catch return ObserverError.UnsafeTree;
    walkConfigTree(alloc, tree_dir.fd, "", &records, 0) catch return ObserverError.UnsafeTree;
    tree_dir.close();
    std.mem.sort(FileRecord, records.items, {}, struct {
        fn lt(_: void, a: FileRecord, b: FileRecord) bool {
            // pathlib sorts rglob results by path components, not by the
            // joined POSIX string: "a/b/c" precedes "a-b" because "a" < "a-b".
            var ai: usize = 0;
            var bi: usize = 0;
            while (ai < a.rel.len and bi < b.rel.len) {
                const a_slash = std.mem.indexOfScalarPos(u8, a.rel, ai, '/') orelse a.rel.len;
                const b_slash = std.mem.indexOfScalarPos(u8, b.rel, bi, '/') orelse b.rel.len;
                const ac = a.rel[ai..a_slash];
                const bc = b.rel[bi..b_slash];
                const cmp = std.mem.order(u8, ac, bc);
                if (cmp != .eq) return cmp == .lt;
                ai = @min(a_slash + 1, a.rel.len + 1);
                bi = @min(b_slash + 1, b.rel.len + 1);
                if (a_slash == a.rel.len or b_slash == b.rel.len) {
                    if (a_slash == a.rel.len and b_slash == b.rel.len) return false;
                    return a_slash == a.rel.len;
                }
            }
            return a.rel.len < b.rel.len;
        }
    }.lt);
    var h = std.crypto.hash.sha2.Sha256.init(.{});
    for (records.items) |record| {
        h.update(record.rel);
        h.update(&[_]u8{0});
        const raw = decodeHex32(&record.sha_hex) catch return ObserverError.UnsafeTree;
        h.update(&raw);
    }
    var raw_digest: [32]u8 = undefined;
    h.final(&raw_digest);
    const tree_hex = std.fmt.bytesToHex(raw_digest, .lower);
    var o = util.objAlloc(alloc);
    try util.putBool(&o, "present", true);
    try util.putBool(&o, "safe", true);
    try util.putStr(&o, "treeSha256", try alloc.dupe(u8, &tree_hex));
    try util.putInt(&o, "files", @intCast(records.items.len));
    return o;
}

// ---------------------------------------------------------------------------
// Fixed-path external commands
// ---------------------------------------------------------------------------

const RUN_ENV = "PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin";
const OUTPUT_LIMIT = 1024 * 1024;
const COMMAND_TIMEOUT_MS: i64 = 20_000;

fn missingValidation() !util.Value {
    var o = util.objAlloc(util.scratch());
    const hex = util.sha256Hex("missing");
    const stable = try util.scratch().dupe(u8, &hex);
    try util.putBool(&o, "ok", false);
    try util.putInt(&o, "returnCode", 66);
    try util.putStr(&o, "outputSha256", stable);
    return o;
}

fn pathExistsFollow(path: []const u8) bool {
    var buf: [fs_max_path]u8 = undefined;
    if (path.len + 1 > buf.len) return false;
    @memcpy(buf[0..path.len], path);
    buf[path.len] = 0;
    const z: [*:0]const u8 = @ptrCast(&buf);
    return linux.errno(linux.faccessat(linux.AT.FDCWD, z, 0, 0)) == .SUCCESS;
}

const fs_max_path = 4096;

fn pythonArgvRepr(alloc: Allocator, argv: []const []const u8) ![]u8 {
    var out = std.array_list.Managed(u8).init(alloc);
    try out.appendSlice("Command '['");
    for (argv, 0..) |arg, i| {
        if (i != 0) try out.appendSlice(", ");
        try out.append('\'');
        try out.appendSlice(arg);
        try out.append('\'');
    }
    try out.appendSlice("]'");
    return out.toOwnedSlice();
}

fn timeoutDigest(alloc: Allocator, argv: []const []const u8) ![64]u8 {
    const prefix = try pythonArgvRepr(alloc, argv);
    const text = try std.fmt.allocPrint(alloc, "{s} timed out after 20 seconds", .{prefix});
    return util.sha256Hex(text);
}

fn timeoutDigestMs(alloc: Allocator, argv: []const []const u8, timeout_ms: i64) ![64]u8 {
    if (timeout_ms == COMMAND_TIMEOUT_MS) return timeoutDigest(alloc, argv);
    const prefix = try pythonArgvRepr(alloc, argv);
    const seconds = @as(f64, @floatFromInt(timeout_ms)) / 1000.0;
    const text = try std.fmt.allocPrint(alloc, "{s} timed out after {d} seconds", .{ prefix, seconds });
    return util.sha256Hex(text);
}

fn spawnErrorDigest(alloc: Allocator, path: []const u8, err: linux.E) ![64]u8 {
    const text = switch (err) {
        .NOENT => try std.fmt.allocPrint(alloc, "[Errno 2] No such file or directory: '{s}'", .{path}),
        .ACCES => try std.fmt.allocPrint(alloc, "[Errno 13] Permission denied: '{s}'", .{path}),
        .PERM => try std.fmt.allocPrint(alloc, "[Errno 1] Operation not permitted: '{s}'", .{path}),
        .NOEXEC => try std.fmt.allocPrint(alloc, "[Errno 8] Exec format error: '{s}'", .{path}),
        else => try std.fmt.allocPrint(alloc, "[Errno {d}] exec failed: '{s}'", .{ @backingInt(err), path }),
    };
    return util.sha256Hex(text);
}

fn makeZ(alloc: Allocator, s: []const u8) ![*:0]const u8 {
    const buf = try alloc.alloc(u8, s.len + 1);
    @memcpy(buf[0..s.len], s);
    buf[s.len] = 0;
    return @ptrCast(buf.ptr);
}

/// Spawn a fixed argv with the same minimal environment as the Python
/// observer. stdout/stderr are merged, drained to EOF and only the first MiB
/// contributes to outputSha256. On timeout the child process group is killed
/// and reaped; no shell is involved.
pub fn runCommand(alloc: Allocator, argv: []const []const u8) !util.Value {
    return runCommandWithTimeout(alloc, argv, COMMAND_TIMEOUT_MS);
}

fn runCommandWithTimeout(alloc: Allocator, argv: []const []const u8, timeout_ms: i64) !util.Value {
    var pipe_fds: [2]linux.fd_t = undefined;
    if (linux.errno(linux.pipe2(&pipe_fds, .{ .CLOEXEC = true, .NONBLOCK = true })) != .SUCCESS)
        return ObserverError.Io;
    const read_fd = pipe_fds[0];
    const write_fd = pipe_fds[1];
    var exec_pipe: [2]linux.fd_t = undefined;
    if (linux.errno(linux.pipe2(&exec_pipe, .{ .CLOEXEC = true })) != .SUCCESS) {
        _ = linux.close(read_fd);
        _ = linux.close(write_fd);
        return ObserverError.Io;
    }
    const exec_read = exec_pipe[0];
    const exec_write = exec_pipe[1];

    const arg_z = try alloc.alloc(?[*:0]const u8, argv.len + 1);
    for (argv, 0..) |arg, i| arg_z[i] = try makeZ(alloc, arg);
    arg_z[argv.len] = null;
    const path_z = arg_z[0].?;
    const env = [2]?[*:0]const u8{ try makeZ(alloc, RUN_ENV), null };

    const pid_rc = linux.fork();
    if (pid_rc == 0) {
        _ = linux.close(read_fd);
        _ = linux.close(exec_read);
        // The parent uses a non-blocking read end; restore blocking writes on
        // the child's stdout/stderr open file description before dup2.
        _ = linux.fcntl(write_fd, linux.F.SETFL, 0);
        _ = linux.dup2(write_fd, 1);
        _ = linux.dup2(write_fd, 2);
        if (write_fd > 2) _ = linux.close(write_fd);
        _ = linux.setpgid(0, 0);
        const e = linux.errno(linux.execve(path_z, @ptrCast(arg_z.ptr), @ptrCast(&env)));
        var code: [8]u8 = std.mem.zeroes([8]u8);
        const value: u64 = @backingInt(e);
        var i: usize = 0;
        while (i < code.len) : (i += 1) code[i] = @truncate(value >> @intCast(i * 8));
        _ = linux.write(exec_write, &code, code.len);
        linux.exit(127);
    }
    if (linux.errno(pid_rc) != .SUCCESS) {
        _ = linux.close(read_fd);
        _ = linux.close(write_fd);
        _ = linux.close(exec_read);
        _ = linux.close(exec_write);
        return ObserverError.Io;
    }
    const pid: linux.pid_t = @intCast(pid_rc);
    _ = linux.setpgid(pid, pid);
    _ = linux.close(write_fd);
    _ = linux.close(exec_write);
    var exec_code: [8]u8 = undefined;
    const exec_n = linux.read(exec_read, &exec_code, exec_code.len);
    _ = linux.close(exec_read);
    const spawn_failed = linux.errno(exec_n) == .SUCCESS and exec_n == exec_code.len;
    var spawn_err: linux.E = .NOENT;
    if (spawn_failed) {
        var value: u64 = 0;
        for (exec_code, 0..) |byte, i| value |= @as(u64, byte) << @intCast(i * 8);
        spawn_err = @fromBackingInt(@intCast(value));
    }

    var h = std.crypto.hash.sha2.Sha256.init(.{});
    var hashed: usize = 0;
    var status: i32 = 0;
    var child_reaped = false;
    var timed_out = false;
    const started = util.nowMillis();
    var buf: [64 * 1024]u8 = undefined;
    var fd_open = true;

    // Drain the merged pipe until EOF. waitpid(WNOHANG) only monitors the
    // direct child; the pipe stays open until descendants also close it.
    while (fd_open) {
        if (!child_reaped) {
            const wrc = linux.wait4(pid, &status, linux.W.NOHANG, null);
            if (linux.errno(wrc) == .SUCCESS and wrc == @as(usize, @intCast(pid))) child_reaped = true;
        }
        const elapsed_ms = util.nowMillis() - started;
        if (!timed_out and elapsed_ms >= timeout_ms) {
            timed_out = true;
            _ = linux.kill(-pid, .KILL);
            _ = linux.kill(pid, .KILL);
        }
        // A descendant that escaped the process group must not hold the pipe
        // open forever after the timeout.
        if (timed_out and elapsed_ms >= timeout_ms + 1000) break;
        var pfd = [_]linux.pollfd{.{ .fd = read_fd, .events = linux.POLL.IN, .revents = 0 }};
        const remaining: i32 = blk: {
            const elapsed = util.nowMillis() - started;
            if (elapsed >= timeout_ms) break :blk 0;
            break :blk @intCast(@min(@as(i64, 250), timeout_ms - elapsed));
        };
        const prc = linux.poll(&pfd, 1, remaining);
        const perr = linux.errno(prc);
        if (perr == .INTR) continue;
        if (perr != .SUCCESS) break;
        if (prc > 0 and (pfd[0].revents & (linux.POLL.IN | linux.POLL.HUP | linux.POLL.ERR)) != 0) {
            while (true) {
                const rrc = linux.read(read_fd, &buf, buf.len);
                if (linux.errno(rrc) == .SUCCESS) {
                    const n: usize = rrc;
                    if (n == 0) {
                        fd_open = false;
                        break;
                    }
                    if (hashed < OUTPUT_LIMIT) {
                        const take = @min(n, OUTPUT_LIMIT - hashed);
                        h.update(buf[0..take]);
                        hashed += take;
                    }
                } else if (linux.errno(rrc) == .INTR) {
                    continue;
                } else if (linux.errno(rrc) == .AGAIN) {
                    break;
                } else {
                    fd_open = false;
                    break;
                }
            }
        }
    }
    _ = linux.close(read_fd);
    if (!child_reaped) _ = linux.wait4(pid, &status, 0, null);

    if (spawn_failed) {
        const spawn_hex = try spawnErrorDigest(alloc, std.mem.span(path_z), spawn_err);
        var o = util.objAlloc(alloc);
        try util.putBool(&o, "ok", false);
        try util.putInt(&o, "returnCode", 127);
        try util.putStr(&o, "outputSha256", try alloc.dupe(u8, &spawn_hex));
        return o;
    }

    if (timed_out) {
        var o = util.objAlloc(alloc);
        try util.putBool(&o, "ok", false);
        try util.putInt(&o, "returnCode", 124);
        try util.putStr(&o, "outputSha256", try alloc.dupe(u8, &try timeoutDigestMs(alloc, argv, timeout_ms)));
        return o;
    }

    var return_code: i32 = 0;
    if (linux.W.IFEXITED(@intCast(status))) {
        return_code = linux.W.EXITSTATUS(@intCast(status));
    } else if (linux.W.IFSIGNALED(@intCast(status))) {
        return_code = -@as(i32, @intCast(@backingInt(linux.W.TERMSIG(@intCast(status)))));
    } else {
        return_code = 127;
    }
    var raw_digest: [32]u8 = undefined;
    h.final(&raw_digest);
    const out_hex = std.fmt.bytesToHex(raw_digest, .lower);
    var o = util.objAlloc(alloc);
    try util.putBool(&o, "ok", return_code == 0);
    try util.putInt(&o, "returnCode", return_code);
    try util.putStr(&o, "outputSha256", try alloc.dupe(u8, &out_hex));
    return o;
}

// ---------------------------------------------------------------------------
// Route topology projection (public for observer and Apply consumers)
// ---------------------------------------------------------------------------

const SELECTOR_KEYS = [_][]const u8{
    "domain", "ip", "network", "port", "protocol", "source", "inboundTag", "user", "email",
};
const INTENT_SELECTOR_KEYS = [_][]const u8{ "domain", "ip", "port", "network", "protocol" };

fn selectorPresent(rule: util.Value, key: []const u8) bool {
    const value = util.get(rule, key) orelse return false;
    return switch (value) {
        .null => false,
        .array => |a| a.items.len != 0,
        else => true,
    };
}

fn selectorFields(alloc: Allocator, rule: util.Value) !util.Value {
    var out = util.arrAlloc(alloc);
    for (SELECTOR_KEYS) |key| {
        if (selectorPresent(rule, key)) try util.append(&out, .{ .string = key });
    }
    return out;
}

fn ruleKind(rule: util.Value) []const u8 {
    if (util.get(rule, "domain")) |v| {
        if (util.isStr(v) or util.isArr(v)) return "domain";
    }
    if (util.get(rule, "ip")) |v| {
        if (util.isStr(v) or util.isArr(v)) return "ip";
    }
    if (util.getStr(rule, "type")) |t| if (util.eql(t, "field")) return "field";
    for (SELECTOR_KEYS) |key| {
        if (rule.object.contains(key)) return "field";
    }
    return "other";
}

fn isManagedRule(rule: util.Value) bool {
    const tag = util.getStr(rule, "tag") orelse return false;
    return util.startsWith(tag, route.MANAGED_PREFIX);
}

fn sanitizedIntentRules(alloc: Allocator, intent: util.Value) !util.Value {
    var out = util.arrAlloc(alloc);
    const rules = util.get(intent, "managedRules") orelse return out;
    if (!util.isArr(rules)) return out;
    for (rules.array.items) |entry| {
        if (!util.isObj(entry)) continue;
        const managed_id = util.getStr(entry, "managedRuleId");
        const valid_id = managed_id != null and route.managedRuleIdValid(managed_id.?);
        const tag = util.getStr(entry, "tag");
        if (!valid_id and (tag == null or tag.?.len == 0)) continue;

        const sel_type = util.getStr(entry, "selectorType") orelse continue;
        var allowed = false;
        for (INTENT_SELECTOR_KEYS) |k| if (util.eql(k, sel_type)) {
            allowed = true;
            break;
        };
        if (!allowed) continue;
        const outbound = util.getStr(entry, "outboundTag") orelse continue;
        if (outbound.len == 0) continue;

        const value = util.get(entry, "selectorValue") orelse continue;
        var safe_value: util.Value = undefined;
        switch (value) {
            .string => |s| {
                if (s.len == 0) continue;
                var arr = util.arrAlloc(alloc);
                try util.append(&arr, .{ .string = s });
                safe_value = arr;
            },
            .array => |a| {
                if (a.items.len == 0) continue;
                var arr = util.arrAlloc(alloc);
                var valid = true;
                for (a.items) |item| {
                    const s = switch (item) {
                        .string => |s| s,
                        else => {
                            valid = false;
                            break;
                        },
                    };
                    if (s.len == 0) {
                        valid = false;
                        break;
                    }
                    try util.append(&arr, .{ .string = s });
                }
                if (!valid) continue;
                safe_value = arr;
            },
            else => continue,
        }

        var clean = util.objAlloc(alloc);
        try util.putStr(&clean, "selectorType", sel_type);
        try util.put(&clean, "selectorValue", safe_value);
        try util.putStr(&clean, "outboundTag", outbound);
        if (valid_id) try util.putStr(&clean, "managedRuleId", managed_id.?);
        if (tag) |t| if (t.len > 0) try util.putStr(&clean, "tag", t);
        try util.append(&out, clean);
    }
    return out;
}

/// Python RouteTopologyProjection.project() schema v2. `raw_routing` is the
/// raw `routing` object (or any non-object -> empty routing). Selector values
/// are represented only by digests; the sole clear outbound strings are the
/// rule's outboundTag and the explicitly allowlisted intent fields.
pub fn projectTopology(
    alloc: Allocator,
    raw_routing: util.Value,
    generation: i64,
    whole_sha: []const u8,
    now: i64,
    intent: util.Value,
) !util.Value {
    // util's JSON object helpers use the thread-local scratch allocator. Make
    // the public allocator contract explicit for Apply/Root consumers.
    const previous_scratch = util.setScratch(alloc);
    defer _ = util.setScratch(previous_scratch);
    const routing = if (util.isObj(raw_routing)) raw_routing else util.objAlloc(alloc);
    const maybe_rules = util.get(routing, "rules");
    const rules = if (maybe_rules != null and util.isArr(maybe_rules.?)) maybe_rules.?.array.items else &[_]util.Value{};

    var safe_rules = util.arrAlloc(alloc);
    for (rules, 0..) |raw_rule, position| {
        // Python calls rule.get and raises AttributeError for a non-object
        // member; the observer then fails closed instead of inventing a rule.
        if (!util.isObj(raw_rule)) return ObserverError.InvalidObservation;
        const rule = raw_rule;
        const fields = try selectorFields(alloc, rule);
        var digests = util.objAlloc(alloc);
        for (fields.array.items) |field_value| {
            const field = field_value.string;
            const value = util.get(rule, field) orelse .null;
            const digest = try route.selectorValueDigest(alloc, field, value);
            try util.putStr(&digests, field, try alloc.dupe(u8, &digest));
        }
        const outbound_value = util.get(rule, "outboundTag") orelse .null;
        const outbound = switch (outbound_value) {
            .string => |s| s,
            else => "",
        };
        var predicate = util.objAlloc(alloc);
        try util.put(&predicate, "selectorTypes", fields);
        try util.put(&predicate, "selectorDigests", digests);
        var outbound_obj = util.objAlloc(alloc);
        try util.putStr(&outbound_obj, "outboundTag", outbound);
        const outbound_digest = try util.digestHex(alloc, outbound_obj);
        try util.putStr(&predicate, "outboundTagDigest", try alloc.dupe(u8, &outbound_digest));
        const predicate_digest = try util.digestHex(alloc, predicate);

        var safe = util.objAlloc(alloc);
        try util.putInt(&safe, "ruleIndex", @intCast(position));
        try util.putStr(&safe, "ruleKind", ruleKind(rule));
        try util.putInt(&safe, "position", @intCast(position));
        try util.put(&safe, "selectorTypes", fields);
        try util.put(&safe, "selectorDigests", digests);
        try util.putStr(&safe, "predicateDigest", try alloc.dupe(u8, &predicate_digest));
        try util.putStr(&safe, "outboundTag", outbound);
        try util.putBool(&safe, "hasCatchAll", fields.array.items.len == 0);
        const managed = isManagedRule(rule);
        try util.putBool(&safe, "isManaged", managed);
        if (managed) {
            const tag = util.getStr(rule, "tag") orelse "";
            var managed_obj = util.objAlloc(alloc);
            try util.putStr(&managed_obj, "managedTag", tag);
            const managed_digest = try util.digestHex(alloc, managed_obj);
            try util.putStr(&safe, "managedId", try alloc.dupe(u8, &managed_digest));
        }
        try util.append(&safe_rules, safe);
    }

    var intent_obj = util.objAlloc(alloc);
    const safe_intent = if (util.isObj(intent)) intent else util.objAlloc(alloc);
    try util.put(&intent_obj, "managedRules", try sanitizedIntentRules(alloc, safe_intent));

    var projection = util.objAlloc(alloc);
    try util.putInt(&projection, "schemaVersion", 2);
    try util.putInt(&projection, "capturedAtEpochSeconds", now);
    try util.putInt(&projection, "configurationGeneration", generation);
    try util.putStr(&projection, "wholeConfigSha256", whole_sha);
    try util.putStr(&projection, "wholeConfigSafeDigest", whole_sha);
    try util.putInt(&projection, "routingRulesCount", @intCast(rules.len));
    try util.put(&projection, "rules", safe_rules);
    try util.put(&projection, "managedRouteIntent", intent_obj);
    return projection;
}

// ---------------------------------------------------------------------------
// Event derivation and stable state fingerprints
// ---------------------------------------------------------------------------

pub fn configDigestValue(obs: ?util.Value, component: []const u8) util.Value {
    const key = if (util.eql(component, "xray")) "xrayConfig" else if (util.eql(component, "nginx")) "nginxConfig" else "installConfig";
    var entry = objectGet(obs, key) orelse util.objAlloc(util.scratch());
    if (!util.isObj(entry) or truthy(entry)) {
        if (!util.isObj(entry)) entry = util.objAlloc(util.scratch());
    }
    if (!truthy(util.get(entry, "present"))) return .{ .string = "" };
    const safe = util.get(entry, "safe");
    if (!truthy(safe)) return .{ .string = "unsafe" };
    if (util.get(entry, "sha256")) |sha| if (truthy(sha)) return sha;
    if (util.get(entry, "treeSha256")) |tree| if (truthy(tree)) return tree;
    return .{ .string = "" };
}

fn validationValue(obs: ?util.Value, component: []const u8) ?bool {
    const key = if (util.eql(component, "xray")) "xrayValidation" else "nginxValidation";
    const value = objectGet(obs, key) orelse return null;
    if (!util.isObj(value)) return null;
    return truthy(util.get(value, "ok"));
}

fn serviceValue(obs: ?util.Value, component: []const u8) ?bool {
    const services = objectGet(obs, "services") orelse return null;
    if (!util.isObj(services)) return null;
    const value = util.get(services, component) orelse return null;
    if (!util.isObj(value)) return null;
    return truthy(util.get(value, "ok"));
}

fn unsafePath(obs: ?util.Value) bool {
    for ([_][]const u8{ "xray", "nginx", "install" }) |component| {
        const key = if (util.eql(component, "xray")) "xrayConfig" else if (util.eql(component, "nginx")) "nginxConfig" else "installConfig";
        const entry = objectGet(obs, key) orelse continue;
        if (!util.isObj(entry)) continue;
        if (truthy(util.get(entry, "present"))) {
            if (util.get(entry, "safe")) |safe| {
                if (safe == .bool and !safe.bool) return true;
            }
        }
    }
    return false;
}

fn makeEvent(alloc: Allocator, event_type: []const u8, component: []const u8, facts: util.Value) !util.Value {
    var event = util.objAlloc(alloc);
    try util.putInt(&event, "schemaVersion", 1);
    try util.putStr(&event, "eventType", event_type);
    try util.putStr(&event, "component", component);
    try util.put(&event, "facts", facts);
    return event;
}

pub fn deriveEvents(alloc: Allocator, previous: ?util.Value, current: util.Value) ![]util.Value {
    var events = std.array_list.Managed(util.Value).init(alloc);
    if (previous == null) {
        var facts = util.objAlloc(alloc);
        try util.putBool(&facts, "firstObservation", true);
        try events.append(try makeEvent(alloc, "baseline_observed", "agent", facts));
        return events.toOwnedSlice();
    }
    for ([_][]const u8{ "xray", "nginx", "install" }) |component| {
        const before = configDigestValue(previous, component);
        const after = configDigestValue(current, component);
        const same = valuesEqual(before, after);
        if (!same) {
            const event_type = try std.fmt.allocPrint(alloc, "{s}_config_changed", .{component});
            var facts = util.objAlloc(alloc);
            try util.put(&facts, "previousConfigDigest", emptyToNull(before));
            try util.put(&facts, "currentConfigDigest", emptyToNull(after));
            try events.append(try makeEvent(alloc, event_type, component, facts));
        }
    }
    for ([_][]const u8{ "xray", "nginx" }) |component| {
        const before = validationValue(previous, component);
        const after = validationValue(current, component);
        if (before != null and after != null and before.? != after.?) {
            if (after.?) {
                const event_type = try std.fmt.allocPrint(alloc, "{s}_validation_recovered", .{component});
                try events.append(try makeEvent(alloc, event_type, component, util.objAlloc(alloc)));
            } else {
                const event_type = try std.fmt.allocPrint(alloc, "{s}_validation_failed", .{component});
                const key = if (util.eql(component, "xray")) "xrayValidation" else "nginxValidation";
                const validation = util.get(current, key) orelse util.objAlloc(alloc);
                const return_code = util.get(validation, "returnCode") orelse .null;
                var facts = util.objAlloc(alloc);
                try util.put(&facts, "returnCode", return_code);
                try events.append(try makeEvent(alloc, event_type, component, facts));
            }
        }
    }
    for ([_][]const u8{ "xray", "nginx" }) |component| {
        const before = serviceValue(previous, component);
        const after = serviceValue(current, component);
        if (before != null and after != null and before.? != after.?) {
            const suffix = if (after.?) "service_up" else "service_down";
            const event_type = try std.fmt.allocPrint(alloc, "{s}_{s}", .{ component, suffix });
            try events.append(try makeEvent(alloc, event_type, component, util.objAlloc(alloc)));
        }
    }
    const before_unsafe = unsafePath(previous);
    const after_unsafe = unsafePath(current);
    if (before_unsafe != after_unsafe) {
        var facts = util.objAlloc(alloc);
        if (after_unsafe) {
            try util.putBool(&facts, "unsafe", true);
            try events.append(try makeEvent(alloc, "unsafe_path_detected", "agent", facts));
        } else {
            try util.putBool(&facts, "unsafe", false);
            try events.append(try makeEvent(alloc, "unsafe_path_recovered", "agent", facts));
        }
    }
    return events.toOwnedSlice();
}

fn valuesEqual(a: util.Value, b: util.Value) bool {
    const ca = util.canonicalAlloc(util.scratch(), a) catch return false;
    const cb = util.canonicalAlloc(util.scratch(), b) catch return false;
    return util.eql(ca, cb);
}

fn emptyToNull(v: util.Value) util.Value {
    // Python `previousConfigDigest or None`: every falsy JSON value becomes
    // null in the event facts.
    return if (truthy(v)) v else .null;
}

pub fn observationStateFingerprint(alloc: Allocator, obs: ?util.Value) ![]u8 {
    if (obs == null) return alloc.dupe(u8, "");
    var v = util.objAlloc(alloc);
    try util.put(&v, "xray", configDigestValue(obs, "xray"));
    try util.put(&v, "nginx", configDigestValue(obs, "nginx"));
    try util.put(&v, "install", configDigestValue(obs, "install"));
    try putNullableBool(&v, "xrayValidation", validationValue(obs, "xray"));
    try putNullableBool(&v, "nginxValidation", validationValue(obs, "nginx"));
    try putNullableBool(&v, "xrayService", serviceValue(obs, "xray"));
    try putNullableBool(&v, "nginxService", serviceValue(obs, "nginx"));
    const hex = try util.digestHex(alloc, v);
    return alloc.dupe(u8, &hex);
}

fn putNullableBool(obj: *util.Value, key: []const u8, value: ?bool) !void {
    if (value) |b| try util.putBool(obj, key, b) else try util.put(obj, key, .null);
}

pub fn transitionEventId(alloc: Allocator, previous_fp: []const u8, current_fp: []const u8, event: util.Value) ![64]u8 {
    var v = util.objAlloc(alloc);
    try util.putStr(&v, "previousStateDigest", previous_fp);
    try util.putStr(&v, "currentStateDigest", current_fp);
    try util.put(&v, "eventType", util.get(event, "eventType") orelse .null);
    try util.put(&v, "component", util.get(event, "component") orelse .null);
    try util.put(&v, "facts", util.get(event, "facts") orelse .null);
    return util.digestHex(alloc, v);
}

// ---------------------------------------------------------------------------
// Checkpoint and exactly-once transition commit
// ---------------------------------------------------------------------------

pub const Checkpoint = struct {
    previousStateDigest: []const u8,
    currentStateDigest: []const u8,
    eventTransitionIds: [][]const u8,
    currentObservation: util.Value,
};

pub fn loadCheckpoint(alloc: Allocator, path: []const u8) !?Checkpoint {
    const st = fs.statTry(path) catch return ObserverError.UnsafeCheckpoint;
    if (st == null) return null;
    if (linux.S.ISLNK(st.?.mode) or !linux.S.ISREG(st.?.mode)) return ObserverError.UnsafeCheckpoint;
    const data = fs.readFileAlloc(alloc, path, 64 * 1024 * 1024) catch return ObserverError.UnsafeCheckpoint;
    const parsed = util.parse(alloc, data) catch return ObserverError.UnsafeCheckpoint;
    const v = parsed.value;
    if (!util.isObj(v)) return ObserverError.UnsafeCheckpoint;
    if (util.getInt(v, "schemaVersion") != CHECKPOINT_SCHEMA_VERSION) return ObserverError.UnsafeCheckpoint;

    const previous = util.getStr(v, "previousStateDigest") orelse return ObserverError.UnsafeCheckpoint;
    if (previous.len != 0 and !isHex64(previous)) return ObserverError.UnsafeCheckpoint;
    const current = util.getStr(v, "currentStateDigest") orelse return ObserverError.UnsafeCheckpoint;
    if (!isHex64(current)) return ObserverError.UnsafeCheckpoint;
    const current_obs = util.get(v, "currentObservation") orelse return ObserverError.UnsafeCheckpoint;
    if (!util.isObj(current_obs)) return ObserverError.UnsafeCheckpoint;
    const ids_value = util.get(v, "eventTransitionIds") orelse return ObserverError.UnsafeCheckpoint;
    if (!util.isArr(ids_value) or ids_value.array.items.len == 0) return ObserverError.UnsafeCheckpoint;

    var ids = try alloc.alloc([]const u8, ids_value.array.items.len);
    for (ids_value.array.items, 0..) |item, i| {
        const id = switch (item) {
            .string => |s| s,
            else => return ObserverError.UnsafeCheckpoint,
        };
        if (!isHex64(id)) return ObserverError.UnsafeCheckpoint;
        for (ids[0..i]) |old| if (util.eql(old, id)) return ObserverError.UnsafeCheckpoint;
        ids[i] = id;
    }
    return .{
        .previousStateDigest = previous,
        .currentStateDigest = current,
        .eventTransitionIds = ids,
        .currentObservation = current_obs,
    };
}

fn readObservation(alloc: Allocator, path: []const u8) ?util.Value {
    const st = fs.statTry(path) catch return null;
    if (st == null or linux.S.ISLNK(st.?.mode) or !linux.S.ISREG(st.?.mode)) return null;
    const parsed = fs.readJson(alloc, path) catch return null;
    if (!util.isObj(parsed.value)) return null;
    return parsed.value;
}

fn diskFingerprint(alloc: Allocator, disk: ?util.Value) ![]u8 {
    if (disk) |value| {
        if (util.isObj(value) and value.object.count() > 0)
            return observationStateFingerprint(alloc, value);
    }
    return alloc.dupe(u8, "");
}

fn writeCheckpoint(path: []const u8, previous_fp: []const u8, current_fp: []const u8, ids: []const [64]u8, current: util.Value) !void {
    var v = util.objAlloc(util.scratch());
    try util.putInt(&v, "schemaVersion", CHECKPOINT_SCHEMA_VERSION);
    try util.putStr(&v, "previousStateDigest", previous_fp);
    try util.putStr(&v, "currentStateDigest", current_fp);
    var id_array = util.arrAlloc(util.scratch());
    for (ids) |id| try util.append(&id_array, .{ .string = try util.scratch().dupe(u8, &id) });
    try util.put(&v, "eventTransitionIds", id_array);
    try util.put(&v, "currentObservation", current);
    fs.writeJson(util.scratch(), path, v, 0o640) catch return ObserverError.Io;
}

fn clearCheckpoint(path: []const u8) !void {
    const st = fs.statTry(path) catch return ObserverError.Io;
    if (st == null) return;
    try fs.unlinkStrict(path);
    try fs.fsyncDir(fs.dirname(path));
}

fn writeObservation(path: []const u8, observation: util.Value) !void {
    fs.writeJson(util.scratch(), path, observation, 0o640) catch return ObserverError.Io;
}

const TransitionPlan = struct {
    previous_fp: []u8,
    current_fp: []u8,
    events: []util.Value,
    ids: [][64]u8,
};

fn planTransition(alloc: Allocator, previous: ?util.Value, current: util.Value) !TransitionPlan {
    const previous_fp = try observationStateFingerprint(alloc, previous);
    const current_fp = try observationStateFingerprint(alloc, current);
    const events = try deriveEvents(alloc, previous, current);
    const ids = try alloc.alloc([64]u8, events.len);
    for (events, 0..) |event, i| ids[i] = try transitionEventId(alloc, previous_fp, current_fp, event);
    return .{ .previous_fp = previous_fp, .current_fp = current_fp, .events = events, .ids = ids };
}

fn sameIds(a: [][]const u8, b: [][64]u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| if (!util.eql(x, &y)) return false;
    return true;
}

fn appendPlannedEvents(journal: *journal_mod.EventJournal, events: []util.Value, ids: [][64]u8, fault: ?[]const u8, resume_pending: bool, recovery_points: bool) !struct { appended: usize, idempotent: usize } {
    var appended: usize = 0;
    var idempotent: usize = 0;
    for (events, ids, 1..) |event, id, index| {
        const id_text: []const u8 = &id;
        // Historical transition ids are scoped to ONE in-flight checkpoint.
        // A fresh real occurrence of O0->O1 must append again; only resuming
        // the same pending transition may skip an already durable event.
        if (resume_pending and try journal.hasTransition(id_text)) {
            idempotent += 1;
            continue;
        }
        var injected = try cloneValue(util.scratch(), event);
        try util.putStr(&injected, "transitionId", try util.scratch().dupe(u8, id_text));
        _ = try journal.appendEvent(injected);
        appended += 1;
        if (recovery_points) {
            try checkFault(fault, "after-pending-event");
        } else {
            const point = try std.fmt.allocPrint(util.scratch(), "after-event-{d}", .{index});
            try checkFault(fault, point);
        }
    }
    return .{ .appended = appended, .idempotent = idempotent };
}

/// Complete a durable pending O0->O1 transition before observing/live
/// committing O2. The checkpoint projection, not live state, is authoritative.
pub fn recoverPendingTransition(
    alloc: Allocator,
    journal: *journal_mod.EventJournal,
    observation_path: []const u8,
    checkpoint_path: []const u8,
    fault: ?[]const u8,
) !?util.Value {
    const checkpoint = try loadCheckpoint(alloc, checkpoint_path) orelse return null;
    const current = checkpoint.currentObservation;
    const current_fp = try observationStateFingerprint(alloc, current);
    if (!util.eql(current_fp, checkpoint.currentStateDigest)) return ObserverError.UnsafeCheckpoint;

    const disk = readObservation(alloc, observation_path);
    const disk_fp = try diskFingerprint(alloc, disk);
    if (util.eql(disk_fp, checkpoint.currentStateDigest)) {
        for (checkpoint.eventTransitionIds) |id| {
            if (!try journal.hasTransition(id)) return ObserverError.UnsafeCheckpoint;
        }
        try clearCheckpoint(checkpoint_path);
        return disk;
    }
    if (!util.eql(disk_fp, checkpoint.previousStateDigest)) return ObserverError.Conflict;

    const plan = try planTransition(alloc, disk, current);
    if (!sameIds(checkpoint.eventTransitionIds, plan.ids)) return ObserverError.UnsafeCheckpoint;
    _ = try appendPlannedEvents(journal, plan.events, plan.ids, fault, true, true);
    try checkFault(fault, "before-pending-observation");
    try writeObservation(observation_path, current);
    try checkFault(fault, "after-pending-observation");
    try clearCheckpoint(checkpoint_path);
    return current;
}

pub const CommitResult = struct { appended: usize, idempotent: usize, transition: bool };

pub fn commitTransition(
    alloc: Allocator,
    journal: *journal_mod.EventJournal,
    observation_path: []const u8,
    checkpoint_path: []const u8,
    previous: ?util.Value,
    current: util.Value,
    fault: ?[]const u8,
) !CommitResult {
    const plan = try planTransition(alloc, previous, current);
    const checkpoint = try loadCheckpoint(alloc, checkpoint_path);

    if (plan.events.len == 0) {
        if (checkpoint != null) {
            const disk = readObservation(alloc, observation_path);
            const disk_fp = try diskFingerprint(alloc, disk);
            if (!util.eql(disk_fp, checkpoint.?.currentStateDigest)) return ObserverError.Conflict;
        }
        try writeObservation(observation_path, current);
        try clearCheckpoint(checkpoint_path);
        return .{ .appended = 0, .idempotent = 0, .transition = false };
    }

    if (checkpoint) |cp| {
        const cp_current_fp = try observationStateFingerprint(alloc, cp.currentObservation);
        const same = util.eql(cp.previousStateDigest, plan.previous_fp) and
            util.eql(cp.currentStateDigest, plan.current_fp) and
            util.eql(cp_current_fp, plan.current_fp) and
            sameIds(cp.eventTransitionIds, plan.ids);
        if (!same) return ObserverError.Conflict;
        const counts = try appendPlannedEvents(journal, plan.events, plan.ids, fault, true, false);
        try checkFault(fault, "before-observation-replace");
        try writeObservation(observation_path, current);
        try checkFault(fault, "after-observation-replace");
        try clearCheckpoint(checkpoint_path);
        return .{ .appended = counts.appended, .idempotent = counts.idempotent, .transition = true };
    }

    try writeCheckpoint(checkpoint_path, plan.previous_fp, plan.current_fp, plan.ids, current);
    try checkFault(fault, "after-checkpoint");
    const counts = try appendPlannedEvents(journal, plan.events, plan.ids, fault, false, false);
    try checkFault(fault, "before-observation-replace");
    try writeObservation(observation_path, current);
    try checkFault(fault, "after-observation-replace");
    try clearCheckpoint(checkpoint_path);
    return .{ .appended = counts.appended, .idempotent = counts.idempotent, .transition = true };
}

// ---------------------------------------------------------------------------
// Observer whole-transaction lock
// ---------------------------------------------------------------------------

pub const ObserverLock = struct {
    fd: linux.fd_t,

    pub fn acquire(path: []const u8) !ObserverLock {
        try fs.mkdirp(fs.dirname(path));
        const f = try fs.createNoFollow(path, 0o600, false);
        const started = util.nowMillis();
        while (true) {
            const rc = linux.flock(f.fd, 2 | 4); // LOCK_EX | LOCK_NB
            switch (linux.errno(rc)) {
                .SUCCESS => return .{ .fd = f.fd },
                .ACCES, .AGAIN => {
                    if (util.nowMillis() - started >= LOCK_TIMEOUT_MS) {
                        f.close();
                        return ObserverError.LockTimeout;
                    }
                    util.sleepMillis(20);
                },
                else => {
                    f.close();
                    return ObserverError.Io;
                },
            }
        }
    }

    pub fn release(self: *ObserverLock) void {
        _ = linux.flock(self.fd, 8); // LOCK_UN
        _ = linux.close(self.fd);
    }
};

// ---------------------------------------------------------------------------
// Live host collection used by main_observer
// ---------------------------------------------------------------------------

pub const Paths = struct {
    root: []const u8,
    rill_config: []const u8,
    output: []const u8,
    topology: []const u8,
    generation: []const u8,
    history: []const u8,
    lock: []const u8,
};

pub fn envOrDefault(name: []const u8, default: []const u8) []const u8 {
    return util.getenv(name) orelse default;
}

pub fn readGeneration(path: []const u8) i64 {
    const data = fs.readFileAlloc(util.scratch(), path, 4096) catch return 0;
    const text = std.mem.trim(u8, data, " \t\r\n\x0b\x0c");
    return std.fmt.parseInt(i64, text, 10) catch 0;
}

pub fn readManagedIntent(alloc: Allocator, path: []const u8) util.Value {
    const st = fs.statTry(path) catch return util.objAlloc(alloc);
    if (st == null or linux.S.ISLNK(st.?.mode) or !linux.S.ISREG(st.?.mode)) return util.objAlloc(alloc);
    const parsed = fs.readJson(alloc, path) catch return util.objAlloc(alloc);
    if (!util.isObj(parsed.value)) return util.objAlloc(alloc);
    const intent = util.get(parsed.value, "managedRouteIntent") orelse return util.objAlloc(alloc);
    return if (util.isObj(intent)) intent else util.objAlloc(alloc);
}

pub fn readXrayRouting(alloc: Allocator, config_path: []const u8, whole_sha: *[]const u8) !?util.Value {
    whole_sha.* = "";
    const st = fs.statTry(config_path) catch return null;
    if (st == null or linux.S.ISLNK(st.?.mode) or !linux.S.ISREG(st.?.mode)) return null;
    // Once a regular config is present, hashing failure propagates exactly
    // like observe.py's unconditional sha(xray_config).
    const digest = try fs.fileSha256NoFollow(config_path);
    whole_sha.* = alloc.dupe(u8, &digest) catch "";
    const data = fs.readFileAlloc(alloc, config_path, 256 * 1024 * 1024) catch return null;
    const parsed = util.parse(alloc, data) catch return null;
    if (!util.isObj(parsed.value)) return null;
    const routing = util.get(parsed.value, "routing") orelse return null;
    return if (util.isObj(routing)) routing else null;
}

pub const HostParts = struct {
    data: util.Value,
    xray_config: []const u8,
    nginx_config: []const u8,
};

pub fn collectObservation(alloc: Allocator, paths: Paths) !HostParts {
    const xray_config = try std.fmt.allocPrint(alloc, "{s}/conf/xray/config.json", .{paths.root});
    const nginx_config = try std.fmt.allocPrint(alloc, "{s}/conf/nginx", .{paths.root});
    const install_config = try std.fmt.allocPrint(alloc, "{s}/conf/install_config.json", .{paths.root});
    const xray_bin = "/usr/local/bin/xray";
    const nginx_bin = "/usr/local/nginx/sbin/nginx";

    var data = util.objAlloc(alloc);
    try util.putInt(&data, "schemaVersion", 1);
    try util.putInt(&data, "capturedAtEpochSeconds", util.nowSeconds());
    try util.put(&data, "xrayConfig", try summarizePath(alloc, xray_config));
    try util.put(&data, "nginxConfig", try summarizePath(alloc, nginx_config));
    try util.put(&data, "installConfig", try summarizePath(alloc, install_config));

    const xray_validation = if (pathExistsFollow(xray_bin) and pathExistsFollow(xray_config))
        try runCommand(alloc, &[_][]const u8{ xray_bin, "run", "-test", "-config", xray_config })
    else
        try missingValidation();
    const nginx_validation = if (pathExistsFollow(nginx_bin))
        try runCommand(alloc, &[_][]const u8{ nginx_bin, "-t" })
    else
        try missingValidation();
    try util.put(&data, "xrayValidation", xray_validation);
    try util.put(&data, "nginxValidation", nginx_validation);

    var services = util.objAlloc(alloc);
    try util.put(&services, "xray", try runCommand(alloc, &[_][]const u8{ "/bin/systemctl", "is-active", "--quiet", "xray" }));
    try util.put(&services, "nginx", try runCommand(alloc, &[_][]const u8{ "/bin/systemctl", "is-active", "--quiet", "nginx" }));
    try util.put(&data, "services", services);
    return .{ .data = data, .xray_config = xray_config, .nginx_config = nginx_config };
}

test "selector digest matches Python canonical material" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const previous_scratch = util.setScratch(a);
    defer _ = util.setScratch(previous_scratch);
    const value = try util.parse(a, "[\"b\",\"a\"]");
    const got = try route.selectorValueDigest(a, "domain", value.value);
    try std.testing.expectEqualStrings("baff4413016b0b815d97f10e57fb5c7c069b07cb915f7c9953873299ce500bc6", &got);
}

test "topology projection matches Python fixed vector" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const previous_scratch = util.setScratch(a);
    defer _ = util.setScratch(previous_scratch);
    const cfg = try util.parse(a,
        \\{"rules":[{"type":"field","domain":["user.example.com","a.example.com"],"ip":["203.0.113.9"],"network":"tcp","outboundTag":"direct"},{"tag":"rill-managed-a1b2c3","type":"field","domain":["managed.example.com"],"outboundTag":"proxy"},{"id":"uuid-secret","privateKey":"TOPSECRET","shortId":"abcdef0123456789","protocol":"reality"}]}
    );
    const intent = try util.parse(a,
        \\{"managedRules":[{"managedRuleId":"valid-ID_1","tag":"rill-managed-000000","selectorType":"domain","selectorValue":["b.example","a.example"],"outboundTag":"direct"},{"tag":"legacy-tag","selectorType":"ip","selectorValue":"198.51.100.1","outboundTag":"proxy"},{"managedRuleId":"bad id","selectorType":"user","selectorValue":"secret@example","outboundTag":"proxy"}]}
    );
    const whole = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    const projection = try projectTopology(a, cfg.value, 7, whole, 1700000000, intent.value);
    const body = try util.canonicalAlloc(a, projection);
    const expected = "{\"capturedAtEpochSeconds\":1700000000,\"configurationGeneration\":7,\"managedRouteIntent\":{\"managedRules\":[{\"managedRuleId\":\"valid-ID_1\",\"outboundTag\":\"direct\",\"selectorType\":\"domain\",\"selectorValue\":[\"b.example\",\"a.example\"],\"tag\":\"rill-managed-000000\"},{\"outboundTag\":\"proxy\",\"selectorType\":\"ip\",\"selectorValue\":[\"198.51.100.1\"],\"tag\":\"legacy-tag\"}]},\"routingRulesCount\":3,\"rules\":[{\"hasCatchAll\":false,\"isManaged\":false,\"outboundTag\":\"direct\",\"position\":0,\"predicateDigest\":\"7d5d5a92f1b749bc7e10408300c8f82df26473555fac4e763f342d92278ccfb0\",\"ruleIndex\":0,\"ruleKind\":\"domain\",\"selectorDigests\":{\"domain\":\"255f96cdd70dca5f81fb8e0baf1ce3c560d07ff1f41dbbe3aec56eb6616fb548\",\"ip\":\"4f3fa942ed7a18e0e4da58f59c5b708d57699568ffb78c0753c72e61005b3ba0\",\"network\":\"0639e7624cdb3e42847e29b6821e5943c9ea5f902f2da7deef49f9a904bdc7c9\"},\"selectorTypes\":[\"domain\",\"ip\",\"network\"]},{\"hasCatchAll\":false,\"isManaged\":true,\"managedId\":\"2d44e4263eb854bfa7abe4bf506ab9f2ea54042b7e2a0a66f6365999a887061e\",\"outboundTag\":\"proxy\",\"position\":1,\"predicateDigest\":\"e04589dc4ed569a12f92a13f102ecbd30d02b62f55153f968a8ba0344d5b8466\",\"ruleIndex\":1,\"ruleKind\":\"domain\",\"selectorDigests\":{\"domain\":\"ffd88e563a4e10176fb15ba9b2eea84c61f006e9b7ac802467dbf657e6702f89\"},\"selectorTypes\":[\"domain\"]},{\"hasCatchAll\":false,\"isManaged\":false,\"outboundTag\":\"\",\"position\":2,\"predicateDigest\":\"7a0a2f9312d0ff42fb8726bded4cff2560200a4268050fc6aab61052becbfd07\",\"ruleIndex\":2,\"ruleKind\":\"field\",\"selectorDigests\":{\"protocol\":\"2e7f98ee601551cb997793b4c51f7171ce6b537bcb1461f4da4c0d86051d28bb\"},\"selectorTypes\":[\"protocol\"]}],\"schemaVersion\":2,\"wholeConfigSafeDigest\":\"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\",\"wholeConfigSha256\":\"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\"}";
    try std.testing.expectEqualStrings(expected, body);
    try std.testing.expect(std.mem.indexOf(u8, body, "TOPSECRET") == null);
}

fn testObservation(a: Allocator, sha: []const u8, ok: bool, service_ok: bool, return_code: ?i64) !util.Value {
    const rc_text = if (return_code) |rc| try std.fmt.allocPrint(a, ",\"returnCode\":{d}", .{rc}) else "";
    const ok_text = if (ok) "true" else "false";
    const svc_text = if (service_ok) "true" else "false";
    const text = try std.fmt.allocPrint(a,
        \\{{"schemaVersion":1,"capturedAtEpochSeconds":1000,"xrayConfig":{{"present":true,"safe":true,"sha256":"{s}"}},"nginxConfig":{{"present":true,"safe":true,"sha256":"A"}},"installConfig":{{"present":false}},"xrayValidation":{{"ok":{s}{s}}},"nginxValidation":{{"ok":true}},"services":{{"xray":{{"ok":{s}}},"nginx":{{"ok":true}}}}}}
    , .{ sha, ok_text, rc_text, svc_text });
    return (try util.parse(a, text)).value;
}

const TmpPaths = struct {
    tmp: util.TestTmp,
    base: []const u8,
    out: []const u8,
    cp: []const u8,
    history: []const u8,

    fn init(a: Allocator) !TmpPaths {
        const tmp = try util.TestTmp.init("observer-transition");
        const base = try a.dupe(u8, tmp.path);
        return .{
            .tmp = tmp,
            .base = base,
            .out = try std.fmt.allocPrint(a, "{s}/observation.json", .{base}),
            .cp = try std.fmt.allocPrint(a, "{s}/{s}", .{ base, CHECKPOINT_NAME }),
            .history = try std.fmt.allocPrint(a, "{s}/history", .{base}),
        };
    }
};

test "pending multi-event transition recovers before newer live state" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const previous_scratch = util.setScratch(a);
    defer _ = util.setScratch(previous_scratch);
    var paths = try TmpPaths.init(a);
    defer paths.tmp.deinit();

    const o0 = try testObservation(a, "A", true, true, null);
    const o1 = try testObservation(a, "B", false, false, 1);
    const o2 = try testObservation(a, "C", false, false, 2);
    fs.writeJson(a, paths.out, o0, 0o640) catch unreachable;
    var journal = journal_mod.EventJournal.initWriter(a, paths.history, SEGMENT_BYTES, TOTAL_BYTES);

    try std.testing.expectError(ObserverError.InjectedFault, commitTransition(a, &journal, paths.out, paths.cp, o0, o1, "after-event-1"));
    var events = try journal.read(null);
    try std.testing.expectEqual(@as(usize, 1), events.len);

    const recovered = (try recoverPendingTransition(a, &journal, paths.out, paths.cp, null)).?;
    events = try journal.read(null);
    try std.testing.expectEqual(@as(usize, 3), events.len);
    try std.testing.expectEqualStrings("B", util.getStr(util.get(recovered, "xrayConfig").?, "sha256").?);

    const result = try commitTransition(a, &journal, paths.out, paths.cp, recovered, o2, null);
    try std.testing.expect(result.transition);
    events = try journal.read(null);
    // O0->O1 has config/validation/service events; O1->O2 only config changes
    // because validation remains failed and xray remains down.
    try std.testing.expectEqual(@as(usize, 4), events.len);
    var config_changes: usize = 0;
    for (events) |event| {
        if (util.eql(util.getStr(event, "eventType") orelse "", "xray_config_changed")) config_changes += 1;
    }
    try std.testing.expectEqual(@as(usize, 2), config_changes);
    try std.testing.expect(!fs.exists(paths.cp));
}

test "checkpoint projection wins over live return code and tampering fails closed" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const previous_scratch = util.setScratch(a);
    defer _ = util.setScratch(previous_scratch);
    var paths = try TmpPaths.init(a);
    defer paths.tmp.deinit();

    const o0 = try testObservation(a, "A", true, true, null);
    const o1 = try testObservation(a, "A", false, true, 1);
    const o2 = try testObservation(a, "A", false, true, 2);
    fs.writeJson(a, paths.out, o0, 0o640) catch unreachable;
    var journal = journal_mod.EventJournal.initWriter(a, paths.history, SEGMENT_BYTES, TOTAL_BYTES);
    try std.testing.expectError(ObserverError.InjectedFault, commitTransition(a, &journal, paths.out, paths.cp, o0, o1, "before-observation-replace"));

    // Structurally valid checkpoint with an inconsistent saved projection.
    _ = (try loadCheckpoint(a, paths.cp)).?;
    const raw = try fs.readFileAlloc(a, paths.cp, 1024 * 1024);
    const parsed = try util.parse(a, raw);
    var tampered = parsed.value;
    try util.putStr(&tampered, "currentStateDigest", "0000000000000000000000000000000000000000000000000000000000000000");
    try fs.writeJson(a, paths.cp, tampered, 0o640);
    try std.testing.expectError(ObserverError.UnsafeCheckpoint, recoverPendingTransition(a, &journal, paths.out, paths.cp, null));
    try std.testing.expect(fs.exists(paths.cp));

    // Restore the original checkpoint bytes, then prove recovery uses rc=1.
    try fs.writeAtomic(paths.cp, raw, 0o640);
    const recovered = (try recoverPendingTransition(a, &journal, paths.out, paths.cp, null)).?;
    const validation = util.get(recovered, "xrayValidation").?;
    try std.testing.expectEqual(@as(i64, 1), util.getInt(validation, "returnCode").?);
    const events = try journal.read(null);
    try std.testing.expectEqual(@as(i64, 1), util.getInt(util.get(events[0], "facts").?, "returnCode").?);
    const after = try commitTransition(a, &journal, paths.out, paths.cp, recovered, o2, null);
    try std.testing.expect(!after.transition);
    try std.testing.expectEqual(@as(usize, 1), (try journal.read(null)).len);
}

test "command output hash nonzero exit and bounded timeout" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const previous_scratch = util.setScratch(a);
    defer _ = util.setScratch(previous_scratch);

    const hello = try runCommand(a, &[_][]const u8{ "/bin/sh", "-c", "printf abc" });
    try std.testing.expectEqual(@as(i64, 0), util.getInt(hello, "returnCode").?);
    try std.testing.expectEqualStrings(&util.sha256Hex("abc"), util.getStr(hello, "outputSha256").?);

    const failed = try runCommand(a, &[_][]const u8{ "/bin/sh", "-c", "printf secret; exit 7" });
    try std.testing.expectEqual(@as(i64, 7), util.getInt(failed, "returnCode").?);
    try std.testing.expectEqualStrings(&util.sha256Hex("secret"), util.getStr(failed, "outputSha256").?);

    const timed = try runCommandWithTimeout(a, &[_][]const u8{ "/bin/sh", "-c", "sleep 5" }, 100);
    try std.testing.expectEqual(@as(i64, 124), util.getInt(timed, "returnCode").?);
    try std.testing.expectEqual(false, util.getBool(timed, "ok").?);

    const much = try runCommand(a, &[_][]const u8{ "/bin/sh", "-c", "head -c 1048577 /dev/zero" });
    try std.testing.expectEqual(@as(i64, 0), util.getInt(much, "returnCode").?);
    const zeros = try a.alloc(u8, OUTPUT_LIMIT);
    @memset(zeros, 0);
    try std.testing.expectEqualStrings(&util.sha256Hex(zeros), util.getStr(much, "outputSha256").?);
}

test "same real transition later is not globally deduplicated" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const previous_scratch = util.setScratch(a);
    defer _ = util.setScratch(previous_scratch);
    var paths = try TmpPaths.init(a);
    defer paths.tmp.deinit();
    const o0 = try testObservation(a, "A", true, true, null);
    const o1 = try testObservation(a, "B", true, true, null);
    var journal = journal_mod.EventJournal.initWriter(a, paths.history, SEGMENT_BYTES, TOTAL_BYTES);
    _ = try commitTransition(a, &journal, paths.out, paths.cp, o0, o1, null);
    _ = try commitTransition(a, &journal, paths.out, paths.cp, o1, o0, null);
    _ = try commitTransition(a, &journal, paths.out, paths.cp, o0, o1, null);
    const events = try journal.read(null);
    try std.testing.expectEqual(@as(usize, 3), events.len);
    const first_tid = util.getStr(events[0], "transitionId").?;
    var occurrences: usize = 0;
    for (events) |event| {
        if (util.eql(util.getStr(event, "transitionId") orelse "", first_tid)) occurrences += 1;
    }
    try std.testing.expectEqual(@as(usize, 2), occurrences);
}
