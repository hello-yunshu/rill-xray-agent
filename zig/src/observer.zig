//! Native host observer: safe observation document, bounded event timeline and
//! the crash-safe exactly-once observation transition.
//!
//! Byte-compatible port of the root observer entrypoint
//! (`scripts/rill_xray_agent_observe.py`) and the canonical Python modules it
//! depends on:
//!
//!   * `events.py`              -> `deriveEvents` / `observationStateFingerprint`
//!   * `event_journal.py`       -> `EventJournal` (segment ring buffer, JSONL)
//!   * `observer_transition.py` -> `commitTransition` / `recoverPendingTransition`
//!   * `locking.py`             -> `ObserverLock`
//!   * `canonical.py`           -> `fsutil.writeJson` (temp+fsync+rename+dirfsync)
//!   * `route_topology.py`      -> `topology.zig`
//!
//! Invariants kept from the reference implementation:
//!
//!   * the observer only ever *reads* host state; it writes safe metadata only
//!     (digests, sizes, booleans, return codes, component ids),
//!   * symlinks are never followed for the config summaries, and a nested
//!     symlink / special file / unreadable member fails the summary closed,
//!   * the whole transaction (journal recovery -> pending transition recovery ->
//!     derive -> journal append -> observation replace -> checkpoint clear) runs
//!     under one cross-process mutex, so exactly-once commit cannot interleave,
//!   * an in-flight transition is recorded in a durable checkpoint carrying the
//!     safe current projection, so a crash is recovered from the checkpoint (not
//!     from the live host state) and no event is lost or duplicated.
const std = @import("std");
const util = @import("util.zig");
const fs = @import("fsutil.zig");
const proc = @import("proc.zig");
const topology = @import("topology.zig");

const linux = std.os.linux;

pub const Allocator = std.mem.Allocator;
pub const Value = util.Value;

/// Observation document schema (xray-observation.v1).
pub const SCHEMA_VERSION: i64 = 1;
/// Pending-transition checkpoint schema (observer_transition.py).
pub const CHECKPOINT_SCHEMA_VERSION: i64 = 2;
pub const CHECKPOINT_NAME = "pending-observation-transition.json";

pub const SEGMENT_BYTES: u64 = 512 * 1024;
pub const TOTAL_BYTES: u64 = 4 * 1024 * 1024;

/// External probe contract: 20 s wall clock, 1 MiB of captured output.
pub const PROBE_TIMEOUT_MS: u64 = 20_000;
pub const PROBE_OUTPUT_LIMIT: usize = 1024 * 1024;
/// `missing` sentinel: the tool is not installed on this host.
pub const MISSING_RETURN_CODE: i32 = 66;
pub const TIMEOUT_RETURN_CODE: i32 = 124;
pub const SPAWN_RETURN_CODE: i32 = 127;

pub const COMPONENTS = [_][]const u8{ "xray", "nginx", "install" };
pub const PROBED_COMPONENTS = [_][]const u8{ "xray", "nginx" };

pub const DEFAULT_OBSERVER_LOCK_TIMEOUT_MS: u64 = 60_000;
const LOCK_RETRY_SLEEP_MS: u64 = 20;

const LOCK_EX: i32 = 2;
const LOCK_NB: i32 = 4;
const LOCK_UN: i32 = 8;

pub const Error = error{
    /// A complete journal line is corrupt (JSON, eventId, sequence) or the
    /// surviving journal has a sequence/segment continuity gap.
    JournalCorrupt,
    /// A symlinked segment or meta file is never trusted.
    JournalSymlink,
    /// meta.json claims committed events no verified segment holds.
    JournalMetaAhead,
    /// Only the writer journal may recover/append (the Runtime reads).
    JournalReadOnly,
    EventInvalid,
    EventTooLarge,
    /// A checkpoint exists but cannot be trusted: fail closed, never discard.
    CheckpointSymlink,
    CheckpointNotRegular,
    CheckpointInvalid,
    /// The checkpoint's saved projection no longer matches its digest.
    CheckpointProjectionInconsistent,
    /// The observation anchor is not the pending transition's previous state.
    CheckpointPreviousMismatch,
    /// The checkpoint's transition ids do not match the derived transition.
    CheckpointIdsMismatch,
    /// The checkpoint converged but a planned event is missing from the journal.
    CheckpointEventMissing,
    /// A conflicting pending transition must be recovered first.
    TransitionConflict,
    /// The observer mutex could not be acquired within its bound.
    ObserverLockTimeout,
    TestInjectedCrash,
};

// ------------------------------------------------------------------- paths

/// Every host path the observer touches. `fromEnv` reproduces the reference
/// script's fixed defaults and environment overrides exactly.
pub const Paths = struct {
    root: []const u8,
    rill_config: []const u8,
    out: []const u8,
    route_topology: []const u8,
    generation_file: []const u8,
    history: []const u8,
    observer_lock: []const u8,
    xray_bin: []const u8 = "/usr/local/bin/xray",
    nginx_bin: []const u8 = "/usr/local/nginx/sbin/nginx",
    systemctl_bin: []const u8 = "/bin/systemctl",

    pub fn fromEnv(alloc: Allocator) !Paths {
        return .{
            .root = try dupeEnv(alloc, "RILL_XRAY_HOST_ROOT", ""),
            .rill_config = try dupeEnv(alloc, "RILL_XRAY_AGENT_RUNTIME_CONFIG", "/etc/rill-xray-agent/config.json"),
            .out = try dupeEnv(alloc, "RILL_XRAY_AGENT_OUTPUT", "/var/lib/rill-xray-agent-xray/status/xray-observation.json"),
            .route_topology = try dupeEnv(alloc, "RILL_XRAY_AGENT_TOPOLOGY", "/var/lib/rill-xray-agent-xray/status/route-topology.json"),
            .generation_file = try dupeEnv(alloc, "RILL_XRAY_AGENT_GENERATION", "/var/lib/rill-xray-agent-root/generation"),
            .history = try dupeEnv(alloc, "RILL_XRAY_AGENT_HISTORY", "/var/lib/rill-xray-agent-xray/history"),
            .observer_lock = try dupeEnv(alloc, "RILL_XRAY_AGENT_LOCK", "/var/lib/rill-xray-agent-xray/.observer.lock"),
        };
    }

    fn dupeEnv(alloc: Allocator, name: []const u8, fallback: []const u8) ![]const u8 {
        const raw = util.getenv(name) orelse return alloc.dupe(u8, fallback);
        return alloc.dupe(u8, raw);
    }

    pub fn xrayConfig(self: Paths, alloc: Allocator) ![]const u8 {
        return std.fmt.allocPrint(alloc, "{s}/conf/xray/config.json", .{self.root});
    }

    pub fn nginxConfig(self: Paths, alloc: Allocator) ![]const u8 {
        return std.fmt.allocPrint(alloc, "{s}/conf/nginx", .{self.root});
    }

    pub fn installConfig(self: Paths, alloc: Allocator) ![]const u8 {
        return std.fmt.allocPrint(alloc, "{s}/conf/install_config.json", .{self.root});
    }

    /// `OUT.parent / CHECKPOINT_NAME`
    pub fn checkpoint(self: Paths, alloc: Allocator) ![]const u8 {
        return std.fmt.allocPrint(alloc, "{s}/{s}", .{ fs.dirname(self.out), CHECKPOINT_NAME });
    }
};

// -------------------------------------------------------- scalar semantics

/// Python truthiness for the JSON value kinds an observation can carry.
pub fn truthy(v: Value) bool {
    return switch (v) {
        .null => false,
        .bool => |x| x,
        .integer => |x| x != 0,
        .float => |x| x != 0,
        .number_string => |x| x.len > 0 and !util.eql(x, "0"),
        .string => |x| x.len > 0,
        .array => |a| a.items.len > 0,
        .object => |o| o.count() > 0,
    };
}

/// Python `len(str) == 64 and all lowercase hex` (observer_transition._HEX64).
pub fn isDigestHex(value: []const u8) bool {
    if (value.len != 64) return false;
    for (value) |c| {
        if (!(std.ascii.isDigit(c) or (c >= 'a' and c <= 'f'))) return false;
    }
    return true;
}

/// Path ordering with Python's `PurePath.__lt__` semantics: the path is
/// compared component by component (not as one flat string), which is what
/// `sorted(Path.rglob("*"))` does. The tree digest therefore matches the
/// reference implementation byte for byte.
pub fn pathOrder(a: []const u8, b: []const u8) std.math.Order {
    var ia = std.mem.splitScalar(u8, a, '/');
    var ib = std.mem.splitScalar(u8, b, '/');
    while (true) {
        const ca = ia.next();
        const cb = ib.next();
        if (ca == null and cb == null) return .eq;
        if (ca == null) return .lt;
        if (cb == null) return .gt;
        switch (std.mem.order(u8, ca.?, cb.?)) {
            .lt => return .lt,
            .gt => return .gt,
            .eq => {},
        }
    }
}

fn pathLess(_: void, a: []const u8, b: []const u8) bool {
    return pathOrder(a, b) == .lt;
}

// ------------------------------------------------------------- stat helpers

/// `Path.exists()`-style probe: follows symlinks, reports absent only on
/// ENOENT. Used to decide whether a validation probe is even run.
fn existsFollow(path: []const u8) bool {
    var buf: [4096]u8 = undefined;
    if (path.len + 1 > buf.len) return false;
    @memcpy(buf[0..path.len], path);
    buf[path.len] = 0;
    const z: [*:0]const u8 = @ptrCast(&buf);
    var st: linux.Statx = std.mem.zeroes(linux.Statx);
    const BASIC: linux.STATX = @bitCast(@as(u32, 0x7ff));
    const rc = linux.statx(linux.AT.FDCWD, z, 0, BASIC, &st);
    return linux.errno(rc) == .SUCCESS;
}

fn statNoFollow(path: []const u8) !?fs.Stat {
    return fs.statTry(path);
}

// ----------------------------------------------------------------- summary

/// Safe summary of a config path, FAIL-CLOSED on any unsafe member.
///
/// One walk of the tree (minimising the TOCTOU window): a nested file symlink,
/// nested directory symlink, dangling symlink, symlink escaping the tree or a
/// non-regular special file reports `{"present":true,"safe":false}`. Symbolic
/// links are never followed, read or persisted. An unreadable member also
/// fails closed. A regular file reports its content SHA-256 and size; a
/// directory reports the tree digest of `relative/posix/path\0 + sha256` over
/// every file, in Python `sorted(rglob("*"))` order, plus the file count.
pub fn summary(alloc: Allocator, path: []const u8) !Value {
    var out = util.objAlloc(alloc);
    const maybe_st = statNoFollow(path) catch return unsafeSummary(alloc);
    const st = maybe_st orelse {
        try util.putBool(&out, "present", false);
        return out;
    };
    if (linux.S.ISLNK(st.mode)) return unsafeSummary(alloc);
    if (linux.S.ISREG(st.mode)) {
        const hex = fs.fileSha256NoFollow(path) catch return unsafeSummary(alloc);
        try util.putBool(&out, "present", true);
        try util.putBool(&out, "safe", true);
        try util.putStr(&out, "sha256", try alloc.dupe(u8, &hex));
        try util.putInt(&out, "size", @intCast(st.size));
        return out;
    }
    if (!linux.S.ISDIR(st.mode)) return unsafeSummary(alloc);

    const TreeFile = struct { rel: []const u8, digest: [32]u8 };
    var files = std.array_list.Managed(TreeFile).init(alloc);
    var pending = std.array_list.Managed([]const u8).init(alloc);
    try pending.append("");
    while (pending.items.len > 0) {
        const dir_rel = pending.items[pending.items.len - 1];
        pending.shrinkRetainingCapacity(pending.items.len - 1);
        const abs = if (dir_rel.len == 0)
            try alloc.dupe(u8, path)
        else
            try std.fmt.allocPrint(alloc, "{s}/{s}", .{ path, dir_rel });
        const dir = fs.openDirNoFollow(abs) catch return unsafeSummary(alloc);
        const names = dir.listNames(alloc) catch {
            dir.close();
            return unsafeSummary(alloc);
        };
        dir.close();
        for (names) |name| {
            const rel = if (dir_rel.len == 0)
                try alloc.dupe(u8, name)
            else
                try std.fmt.allocPrint(alloc, "{s}/{s}", .{ dir_rel, name });
            const child = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ path, rel });
            const cst = (statNoFollow(child) catch return unsafeSummary(alloc)) orelse
                return unsafeSummary(alloc);
            if (linux.S.ISLNK(cst.mode)) return unsafeSummary(alloc);
            if (linux.S.ISREG(cst.mode)) {
                const digest = fileSha256Raw(child) catch return unsafeSummary(alloc);
                try files.append(.{ .rel = rel, .digest = digest });
            } else if (linux.S.ISDIR(cst.mode)) {
                try pending.append(rel);
            } else {
                // fifo / socket / device / ... : never a legal config member.
                return unsafeSummary(alloc);
            }
        }
    }
    std.mem.sort(TreeFile, files.items, {}, struct {
        fn lt(_: void, a: TreeFile, b: TreeFile) bool {
            return pathLess({}, a.rel, b.rel);
        }
    }.lt);
    var h = std.crypto.hash.sha2.Sha256.init(.{});
    for (files.items) |f| {
        h.update(f.rel);
        h.update("\x00");
        h.update(&f.digest);
    }
    var raw: [32]u8 = undefined;
    h.final(&raw);
    const hex = std.fmt.bytesToHex(raw, .lower);

    try util.putBool(&out, "present", true);
    try util.putBool(&out, "safe", true);
    try util.putStr(&out, "treeSha256", try alloc.dupe(u8, &hex));
    try util.putInt(&out, "files", @intCast(files.items.len));
    return out;
}

fn unsafeSummary(alloc: Allocator) !Value {
    var out = util.objAlloc(alloc);
    try util.putBool(&out, "present", true);
    try util.putBool(&out, "safe", false);
    return out;
}

fn fileSha256Raw(path: []const u8) ![32]u8 {
    const f = try fs.openReadNoFollow(path);
    defer f.close();
    var h = std.crypto.hash.sha2.Sha256.init(.{});
    var buf: [64 * 1024]u8 = undefined;
    while (true) {
        const n = try f.read(&buf);
        if (n == 0) break;
        h.update(buf[0..n]);
    }
    var out: [32]u8 = undefined;
    h.final(&out);
    return out;
}

// ------------------------------------------------------------------- probes

fn verdict(alloc: Allocator, ok: bool, code: i32, hex: [64]u8) !Value {
    var out = util.objAlloc(alloc);
    try util.putBool(&out, "ok", ok);
    try util.putInt(&out, "returnCode", code);
    // `hex` is a by-value copy: the stored slice must own its bytes.
    try util.putStr(&out, "outputSha256", try alloc.dupe(u8, &hex));
    return out;
}

/// `{"ok": false, "returnCode": 66, "outputSha256": sha256("missing")}` : the
/// tool is not installed on this host, so no probe was run at all.
pub fn missingProbe(alloc: Allocator) !Value {
    return verdict(alloc, false, MISSING_RETURN_CODE, util.sha256Hex("missing"));
}

/// Python `repr(str)` / `str(list)` for the fixed argv vectors used here.
fn pythonListRepr(alloc: Allocator, argv: []const []const u8) ![]u8 {
    var out = std.array_list.Managed(u8).init(alloc);
    try out.append('[');
    for (argv, 0..) |arg, idx| {
        if (idx != 0) try out.appendSlice(", ");
        try out.append('\'');
        try out.appendSlice(arg);
        try out.append('\'');
    }
    try out.append(']');
    return out.toOwnedSlice();
}

/// Python `str(OSError)` for the errno values a spawn can realistically report.
fn pythonOserrMessage(alloc: Allocator, path: []const u8, e: linux.E) ![]const u8 {
    const code: i32 = @intFromEnum(e);
    const text = switch (e) {
        .NOENT => "No such file or directory",
        .ACCES => "Permission denied",
        .PERM => "Operation not permitted",
        .NOTDIR => "Not a directory",
        .ISDIR => "Is a directory",
        .NOEXEC => "Exec format error",
        else => "Unknown error",
    };
    return std.fmt.allocPrint(alloc, "[Errno {d}] {s}: '{s}'", .{ code, text, path });
}

fn execFailureMessage(alloc: Allocator, path: []const u8) !?[]const u8 {
    const maybe_st = fs.statTry(path) catch |err| switch (err) {
        fs.FsError.AccessDenied => return try pythonOserrMessage(alloc, path, .ACCES),
        else => return null,
    };
    if (maybe_st == null) return try pythonOserrMessage(alloc, path, .NOENT);
    return null;
}

/// Bounded external probe: merged stdout+stderr, only the SHA-256 of the first
/// 1 MiB is kept. Failure codes and digests mirror the reference: 66 when the
/// tool is absent, 124 on timeout, 127 when the process could not be spawned.
pub fn runProbe(alloc: Allocator, argv: []const []const u8) !Value {
    const result = proc.run(alloc, argv, PROBE_TIMEOUT_MS, PROBE_OUTPUT_LIMIT) catch {
        const msg = try pythonOserrMessage(alloc, argv[0], .NOENT);
        return verdict(alloc, false, SPAWN_RETURN_CODE, util.sha256Hex(msg));
    };
    if (result.code == TIMEOUT_RETURN_CODE) {
        const repr = try pythonListRepr(alloc, argv);
        const msg = try std.fmt.allocPrint(
            alloc,
            "Command '{s}' timed out after {d} seconds",
            .{ repr, PROBE_TIMEOUT_MS / 1000 },
        );
        return verdict(alloc, false, TIMEOUT_RETURN_CODE, util.sha256Hex(msg));
    }
    if (result.code == SPAWN_RETURN_CODE and result.output.len == 0) {
        // The child's execve failed; the reference surfaced that as an OSError
        // (same 127 outcome) whose message is what it digested.
        if (try execFailureMessage(alloc, argv[0])) |msg| {
            return verdict(alloc, false, SPAWN_RETURN_CODE, util.sha256Hex(msg));
        }
    }
    const captured = result.output[0..@min(result.output.len, PROBE_OUTPUT_LIMIT)];
    return verdict(alloc, result.code == 0, result.code, util.sha256Hex(captured));
}

// -------------------------------------------------------------- observation

/// Build the safe observation document (`xray-observation.v1`).
pub fn buildObservation(alloc: Allocator, paths: Paths) !Value {
    const xray_config = try paths.xrayConfig(alloc);
    const nginx_config = try paths.nginxConfig(alloc);
    const install_config = try paths.installConfig(alloc);

    var data = util.objAlloc(alloc);
    try util.putInt(&data, "schemaVersion", SCHEMA_VERSION);
    try util.putInt(&data, "capturedAtEpochSeconds", util.nowSeconds());
    try util.put(&data, "xrayConfig", try summary(alloc, xray_config));
    try util.put(&data, "nginxConfig", try summary(alloc, nginx_config));
    try util.put(&data, "installConfig", try summary(alloc, install_config));

    // `xray run -test -config <root config>` only when both the binary and the
    // config exist; otherwise the tool was never usable on this host.
    const xray_validation = if (existsFollow(paths.xray_bin) and existsFollow(xray_config))
        try runProbe(alloc, &.{ paths.xray_bin, "run", "-test", "-config", xray_config })
    else
        try missingProbe(alloc);
    try util.put(&data, "xrayValidation", xray_validation);

    const nginx_validation = if (existsFollow(paths.nginx_bin))
        try runProbe(alloc, &.{ paths.nginx_bin, "-t" })
    else
        try missingProbe(alloc);
    try util.put(&data, "nginxValidation", nginx_validation);

    var services = util.objAlloc(alloc);
    try util.put(&services, "xray", try runProbe(alloc, &.{ paths.systemctl_bin, "is-active", "--quiet", "xray" }));
    try util.put(&services, "nginx", try runProbe(alloc, &.{ paths.systemctl_bin, "is-active", "--quiet", "nginx" }));
    try util.put(&data, "services", services);
    return data;
}

// ------------------------------------------------------- route topology

/// Root-owned configuration generation; a missing/unreadable/unparseable file
/// fails closed to 0 (a fresh install has no committed generation yet).
pub fn readGeneration(alloc: Allocator, path: []const u8) i64 {
    const bytes = fs.readFileAlloc(alloc, path, 64 * 1024) catch return 0;
    const trimmed = std.mem.trim(u8, bytes, " \t\r\n");
    if (trimmed.len == 0) return 0;
    var body = trimmed;
    var negative = false;
    if (body[0] == '+' or body[0] == '-') {
        negative = body[0] == '-';
        body = body[1..];
    }
    if (body.len == 0) return 0;
    const value = std.fmt.parseInt(i64, body, 10) catch return 0;
    return if (negative) -value else value;
}

/// Root-authoritative managed-route intent. Only a regular, non-symlinked,
/// parseable Rill config contributes; anything else fails closed to "absent".
pub fn readManagedRouteIntent(alloc: Allocator, path: []const u8) ?Value {
    const st = (fs.statTry(path) catch return null) orelse return null;
    if (!linux.S.ISREG(st.mode)) return null;
    const bytes = fs.readFileAlloc(alloc, path, 16 * 1024 * 1024) catch return null;
    const parsed = util.parse(alloc, bytes) catch return null;
    if (!util.isObj(parsed.value)) return null;
    const intent = util.get(parsed.value, "managedRouteIntent") orelse return null;
    if (!util.isObj(intent)) return null;
    return intent;
}

/// Safe, secret-free route-topology projection (§P0-4/§P0-2): selector values
/// are persisted as digests only, and a missing/unparseable config yields an
/// EMPTY projection (fail closed), never a partial leak.
pub fn routeTopologyProjection(alloc: Allocator, paths: Paths) !Value {
    const xray_config = try paths.xrayConfig(alloc);
    var routing = util.objAlloc(alloc);
    var whole_digest: []const u8 = "";
    const st = try fs.statTry(xray_config);
    if (st) |s| {
        if (linux.S.ISREG(s.mode)) {
            const bytes = try fs.readFileAlloc(alloc, xray_config, 16 * 1024 * 1024);
            if (util.parse(alloc, bytes)) |parsed| {
                if (util.isObj(parsed.value)) {
                    if (util.get(parsed.value, "routing")) |r| {
                        if (util.isObj(r)) routing = r;
                    }
                }
            } else |_| {}
            // The generation binding must describe the bytes actually on disk,
            // even when the document could not be parsed.
            const hex = try fs.fileSha256NoFollow(xray_config);
            whole_digest = try alloc.dupe(u8, &hex);
        }
    }
    const intent = readManagedRouteIntent(alloc, paths.rill_config);
    return topology.project(
        alloc,
        routing,
        readGeneration(alloc, paths.generation_file),
        whole_digest,
        util.nowSeconds(),
        intent,
    );
}

// ------------------------------------------------------------------ journal

pub const Recovered = struct {
    next_sequence: i64,
    next_segment: i64,
    events: []Value,
    meta_reconciled: bool,
    truncated_tail: bool,
};

const Meta = struct { next_sequence: i64, next_segment: i64 };

/// Bounded, crash-safe event journal (byte-compatible with Python's
/// EventJournal on-disk layout):
///
///     events-000001.jsonl   one canonical event per line
///     events-000002.jsonl   ...
///     meta.json             {nextSequence, nextSegment}  (advisory only)
///
/// The verified segments are authoritative: every complete line is re-validated
/// (JSON object, eventId digest, integer sequence, no duplicates) and the
/// surviving events must form a continuous suffix. A torn tail is legal only on
/// the newest active segment (a crash torn write); a torn tail on a closed
/// historical segment is evidence corruption and fails closed for writers and
/// readers alike. Rollover victims are deleted only after the new event is
/// durable, so a crash mid-rollover can never lose committed history.
pub const EventJournal = struct {
    alloc: Allocator,
    root: []const u8,
    segment_bytes: u64 = SEGMENT_BYTES,
    total_bytes: u64 = TOTAL_BYTES,
    read_only: bool = false,
    now: ?i64 = null,

    pub fn init(alloc: Allocator, root: []const u8, segment_bytes: u64, total_bytes: u64) EventJournal {
        return .{ .alloc = alloc, .root = root, .segment_bytes = segment_bytes, .total_bytes = total_bytes };
    }

    fn time(self: *EventJournal) i64 {
        return self.now orelse util.nowSeconds();
    }

    pub fn lockPath(self: *EventJournal, alloc: Allocator) ![]u8 {
        return std.fmt.allocPrint(alloc, "{s}/.journal.lock", .{self.root});
    }

    fn segmentPath(self: *EventJournal, alloc: Allocator, name: []const u8) ![]u8 {
        return std.fmt.allocPrint(alloc, "{s}/{s}", .{ self.root, name });
    }

    fn segmentPathFor(self: *EventJournal, alloc: Allocator, num: i64) ![]u8 {
        // Unsigned formatting: a signed `{d:0>6}` emits a '+' sign for the fill
        // character and would produce a non-canonical segment name.
        const n: u64 = @intCast(num);
        return std.fmt.allocPrint(alloc, "{s}/events-{d:0>6}.jsonl", .{ self.root, n });
    }

    fn metaPath(self: *EventJournal, alloc: Allocator) ![]u8 {
        return std.fmt.allocPrint(alloc, "{s}/meta.json", .{self.root});
    }

    /// `int(name[len('events-'):-len('.jsonl')])` : a non-numeric segment name
    /// is not a legal segment and fails closed.
    fn segmentNumber(name: []const u8) !i64 {
        const rest = name["events-".len .. name.len - ".jsonl".len];
        if (rest.len == 0) return Error.JournalCorrupt;
        for (rest) |c| if (!std.ascii.isDigit(c)) return Error.JournalCorrupt;
        return std.fmt.parseInt(i64, rest, 10) catch Error.JournalCorrupt;
    }

    /// All `events-*.jsonl` names, sorted (including symlinks so the caller can
    /// reject them). A missing/unreadable root reads as empty, like `glob`.
    fn segmentNames(self: *EventJournal) ![][]u8 {
        const alloc = self.alloc;
        var out = std.array_list.Managed([]u8).init(alloc);
        const names = try fs.listNames(alloc, self.root);
        for (names) |name| {
            if (!util.startsWith(name, "events-")) continue;
            if (!util.endsWith(name, ".jsonl")) continue;
            if (name.len < "events-.jsonl".len) continue;
            try out.append(name);
        }
        std.mem.sort([]u8, out.items, {}, struct {
            fn lt(_: void, a: []u8, b: []u8) bool {
                return std.mem.lessThan(u8, a, b);
            }
        }.lt);
        return out.toOwnedSlice();
    }

    fn dataSegmentNames(self: *EventJournal) ![][]u8 {
        const alloc = self.alloc;
        var out = std.array_list.Managed([]u8).init(alloc);
        const names = try self.segmentNames();
        for (names) |name| {
            const p = try self.segmentPath(alloc, name);
            if (fs.isSymlink(p)) continue;
            try out.append(name);
        }
        return out.toOwnedSlice();
    }

    fn totalSize(self: *EventJournal) !u64 {
        const alloc = self.alloc;
        var total: u64 = 0;
        const names = try self.dataSegmentNames();
        for (names) |name| {
            const p = try self.segmentPath(alloc, name);
            const st = (fs.statTry(p) catch continue) orelse continue;
            total += st.size;
        }
        return total;
    }

    /// meta.json is advisory only. A symlinked meta is never trusted; malformed
    /// meta is treated as absent so segment-directed recovery rebuilds it.
    fn readMeta(self: *EventJournal) !?Meta {
        const alloc = self.alloc;
        const p = try self.metaPath(alloc);
        const maybe_st = fs.statTry(p) catch return Error.JournalCorrupt;
        const st = maybe_st orelse return null;
        if (linux.S.ISLNK(st.mode)) return Error.JournalSymlink;
        if (!linux.S.ISREG(st.mode)) return null;
        const bytes = fs.readFileAlloc(alloc, p, 1024 * 1024) catch return null;
        const parsed = util.parse(alloc, bytes) catch return null;
        if (!util.isObj(parsed.value)) return null;
        if ((util.getInt(parsed.value, "schemaVersion") orelse 0) != 1) return null;
        const next_sequence = util.getInt(parsed.value, "nextSequence") orelse return null;
        const next_segment = util.getInt(parsed.value, "nextSegment") orelse return null;
        return .{ .next_sequence = next_sequence, .next_segment = next_segment };
    }

    fn writeMeta(self: *EventJournal, next_sequence: i64, next_segment: i64) !void {
        const alloc = self.alloc;
        var meta = util.objAlloc(alloc);
        try util.putInt(&meta, "schemaVersion", 1);
        try util.putInt(&meta, "nextSequence", next_sequence);
        try util.putInt(&meta, "nextSegment", next_segment);
        try fs.writeJson(alloc, try self.metaPath(alloc), meta, 0o640);
    }

    fn splitTail(raw: []const u8) struct { complete: []const u8, tail: ?[]const u8 } {
        if (util.endsWith(raw, "\n")) return .{ .complete = raw, .tail = null };
        const idx = std.mem.lastIndexOfScalar(u8, raw, '\n') orelse
            return .{ .complete = raw[0..0], .tail = raw };
        return .{ .complete = raw[0 .. idx + 1], .tail = raw[idx + 1 ..] };
    }

    fn lineDigest(alloc: Allocator, event: Value) ![]const u8 {
        var base = util.objAlloc(alloc);
        var it = event.object.iterator();
        while (it.next()) |e| {
            if (util.eql(e.key_ptr.*, "eventId")) continue;
            try base.object.put(alloc, e.key_ptr.*, e.value_ptr.*);
        }
        return try alloc.dupe(u8, &(try util.digestHex(alloc, base)));
    }

    /// Rebuild authoritative journal state from the verified segments.
    fn recoverInner(self: *EventJournal, recover_tail: bool) !Recovered {
        const alloc = self.alloc;
        const raw_meta = try self.readMeta();
        const names = try self.segmentNames();

        var newest_segment: i64 = 0;
        for (names) |name| {
            const num = try segmentNumber(name);
            const p = try self.segmentPath(alloc, name);
            const st = (fs.statTry(p) catch return Error.JournalCorrupt) orelse
                return Error.JournalCorrupt;
            if (linux.S.ISLNK(st.mode)) return Error.JournalSymlink;
            newest_segment = @max(newest_segment, num);
        }

        var events = std.array_list.Managed(Value).init(alloc);
        var seen = std.AutoHashMap(i64, void).init(alloc);
        var max_sequence: i64 = 0;
        var truncated = false;

        for (names) |name| {
            const num = try segmentNumber(name);
            const p = try self.segmentPath(alloc, name);
            var raw: []const u8 = try fs.readFileAlloc(alloc, p, 256 * 1024 * 1024);
            if (raw.len == 0) continue;
            const split = splitTail(raw);
            if (split.tail != null) {
                if (num != newest_segment) {
                    // A closed historical segment can never carry a legal crash
                    // torn write: never truncate, never silently skip it.
                    return Error.JournalCorrupt;
                }
                if (!self.read_only and recover_tail) {
                    const f = try fs.createNoFollow(p, 0o640, false);
                    const rc = linux.ftruncate(f.fd, @intCast(split.complete.len));
                    if (linux.errno(rc) != .SUCCESS) {
                        f.close();
                        return Error.JournalCorrupt;
                    }
                    f.sync() catch {
                        f.close();
                        return Error.JournalCorrupt;
                    };
                    f.close();
                    try fs.fsyncDir(self.root);
                    truncated = true;
                }
                raw = split.complete;
            }
            var lines = std.mem.splitScalar(u8, raw, '\n');
            while (lines.next()) |line| {
                if (line.len == 0) continue;
                const parsed = util.parse(alloc, line) catch return Error.JournalCorrupt;
                const event = parsed.value;
                if (!util.isObj(event)) return Error.JournalCorrupt;
                const event_id = util.getStr(event, "eventId") orelse return Error.JournalCorrupt;
                const digest = try lineDigest(alloc, event);
                if (!util.eql(event_id, digest)) return Error.JournalCorrupt;
                const sequence = util.getInt(event, "sequence") orelse return Error.JournalCorrupt;
                if (seen.contains(sequence)) return Error.JournalCorrupt;
                try seen.put(sequence, {});
                try events.append(event);
                max_sequence = @max(max_sequence, sequence);
            }
        }

        // Sequence continuity: legal rollover evicts the OLDEST prefix, so the
        // first surviving sequence may exceed 1, but a gap inside the surviving
        // set means a committed event was lost.
        if (events.items.len > 1) {
            std.mem.sort(Value, events.items, {}, struct {
                fn lt(_: void, a: Value, b: Value) bool {
                    return (util.getInt(a, "sequence") orelse 0) < (util.getInt(b, "sequence") orelse 0);
                }
            }.lt);
            var i: usize = 1;
            while (i < events.items.len) : (i += 1) {
                const a = util.getInt(events.items[i - 1], "sequence") orelse 0;
                const b = util.getInt(events.items[i], "sequence") orelse 0;
                if (b != a + 1) return Error.JournalCorrupt;
            }
        }

        // Segment continuity: the surviving data segments must likewise form a
        // continuous suffix (symlinks were already rejected above).
        const data_names = try self.dataSegmentNames();
        if (data_names.len > 1) {
            var prev_num: i64 = 0;
            var first = true;
            for (data_names) |name| {
                const num = try segmentNumber(name);
                if (!first and num != prev_num + 1) return Error.JournalCorrupt;
                first = false;
                prev_num = num;
            }
        }

        const next_sequence = max_sequence + 1;
        const next_segment = newest_segment + 1;
        var meta_reconciled = false;
        if (raw_meta) |meta| {
            if (meta.next_sequence - 1 > max_sequence) return Error.JournalMetaAhead;
            if (meta.next_sequence != next_sequence or meta.next_segment != next_segment) {
                meta_reconciled = true;
                if (!self.read_only) try self.writeMeta(next_sequence, next_segment);
            }
        } else if (events.items.len > 0) {
            meta_reconciled = true;
            if (!self.read_only) try self.writeMeta(next_sequence, next_segment);
        }

        return .{
            .next_sequence = next_sequence,
            .next_segment = next_segment,
            .events = try events.toOwnedSlice(),
            .meta_reconciled = meta_reconciled,
            .truncated_tail = truncated,
        };
    }

    /// Writer-facing reconciliation entry point (called once at startup).
    pub fn recover(self: *EventJournal) !Recovered {
        if (self.read_only) return Error.JournalReadOnly;
        try fs.mkdirp(self.root);
        var lock = try fs.FileLock.acquire(try self.lockPath(self.alloc));
        defer lock.release();
        return self.recoverInner(true);
    }

    /// Append one committed event, returning it with its assigned `sequence`
    /// and `eventId`.
    pub fn appendEvent(self: *EventJournal, event: Value) !Value {
        if (self.read_only) return Error.JournalReadOnly;
        if (!util.isObj(event)) return Error.EventInvalid;
        if ((util.getInt(event, "schemaVersion") orelse 0) != 1) return Error.EventInvalid;
        const event_type = util.getStr(event, "eventType") orelse return Error.EventInvalid;
        if (event_type.len == 0) return Error.EventInvalid;

        const alloc = self.alloc;
        var lock = try fs.FileLock.acquire(try self.lockPath(alloc));
        defer lock.release();
        const state = try self.recoverInner(true);

        var out = try util.clone(alloc, event);
        try util.putInt(&out, "sequence", state.next_sequence);
        if (util.get(out, "capturedAtEpochSeconds") == null) {
            try util.putInt(&out, "capturedAtEpochSeconds", self.time());
        }
        const existing_id = util.getStr(out, "eventId");
        if (existing_id == null or existing_id.?.len == 0) {
            try util.putStr(&out, "eventId", try lineDigest(alloc, out));
        }

        const body = try util.canonicalAlloc(alloc, out);
        const line = try std.fmt.allocPrint(alloc, "{s}\n", .{body});
        if (line.len > self.segment_bytes) return Error.EventTooLarge;

        // Aggregate into the ACTIVE (newest existing) segment and rotate exactly
        // once at the size boundary; `nextSegment` is the number to CREATE.
        var seg_num = state.next_segment - 1;
        if (seg_num < 1) seg_num = 1;
        var seg_path = try self.segmentPathFor(alloc, seg_num);
        if (try fs.statTry(seg_path)) |st| {
            if (st.size + line.len > self.segment_bytes) {
                seg_num += 1;
                seg_path = try self.segmentPathFor(alloc, seg_num);
            }
        }
        if (try fs.statTry(seg_path)) |st| {
            if (linux.S.ISLNK(st.mode)) return Error.JournalSymlink;
            if (!linux.S.ISREG(st.mode)) return Error.JournalCorrupt;
        }
        // 0644 like Python's `Path.open('ab')`: the unprivileged Runtime reads
        // this timeline, and a segment must never become unreadable because the
        // history directory is not group-inherited.
        const f = try fs.openAppendNoFollow(seg_path, 0o644);
        f.writeAll(line) catch {
            f.close();
            return Error.JournalCorrupt;
        };
        f.sync() catch {
            f.close();
            return Error.JournalCorrupt;
        };
        f.close();
        try fs.fsyncDir(self.root);

        // Only now delete rollover victims (oldest first, never the segment just
        // written) so a crash mid-rollover cannot lose committed history.
        while (try self.totalSize() > self.total_bytes) {
            const data_names = try self.dataSegmentNames();
            if (data_names.len <= 1) break;
            fs.unlink(try self.segmentPath(alloc, data_names[0]));
            try fs.fsyncDir(self.root);
        }

        try self.writeMeta(state.next_sequence + 1, seg_num + 1);
        return out;
    }

    /// Validated events in append order. A torn tail on the newest segment is
    /// skipped (uncommitted); any other corruption fails closed.
    pub fn read(self: *EventJournal, limit: ?usize) ![]Value {
        const state = try self.recoverInner(false);
        if (limit) |n| {
            if (state.events.len > n) return state.events[state.events.len - n ..];
        }
        return state.events;
    }

    /// True when an event carrying this transition identity is already durable.
    pub fn hasTransition(self: *EventJournal, transition_id: []const u8) !bool {
        if (transition_id.len == 0) return false;
        const state = try self.recoverInner(false);
        for (state.events) |event| {
            if (util.getStr(event, "transitionId")) |tid| {
                if (util.eql(tid, transition_id)) return true;
            }
        }
        return false;
    }

    pub fn verify(self: *EventJournal) !struct { events: usize, segments: usize, total_bytes: u64 } {
        const state = try self.recoverInner(false);
        const names = try self.segmentNames();
        return .{
            .events = state.events.len,
            .segments = names.len,
            .total_bytes = try self.totalSize(),
        };
    }
};

// -------------------------------------------------------------- state model

fn configKey(component: []const u8) []const u8 {
    if (util.eql(component, "xray")) return "xrayConfig";
    if (util.eql(component, "nginx")) return "nginxConfig";
    return "installConfig";
}

fn configEntry(obs: ?Value, component: []const u8) Value {
    const o = obs orelse return util.newObj();
    const v = util.get(o, configKey(component)) orelse return util.newObj();
    return if (util.isObj(v)) v else util.newObj();
}

/// Deterministic safe fingerprint of a component's config summary: only the
/// project-internal hashes and presence/safety booleans, never a config body.
pub fn configDigest(obs: ?Value, component: []const u8) []const u8 {
    const entry = configEntry(obs, component);
    const present = util.get(entry, "present") orelse return "";
    if (!truthy(present)) return "";
    const safe = util.get(entry, "safe") orelse return "unsafe";
    if (!truthy(safe)) return "unsafe";
    if (util.getStr(entry, "sha256")) |s| {
        if (s.len > 0) return s;
    }
    if (util.getStr(entry, "treeSha256")) |s| {
        if (s.len > 0) return s;
    }
    return "";
}

fn validationState(obs: ?Value, component: []const u8) ?bool {
    const o = obs orelse return null;
    const key = if (util.eql(component, "xray")) "xrayValidation" else "nginxValidation";
    const block = util.get(o, key) orelse return null;
    if (!util.isObj(block)) return null;
    const ok = util.get(block, "ok") orelse return false;
    return truthy(ok);
}

fn serviceState(obs: ?Value, component: []const u8) ?bool {
    const o = obs orelse return null;
    const services = util.get(o, "services") orelse return null;
    if (!util.isObj(services)) return null;
    const value = util.get(services, component) orelse return null;
    if (!util.isObj(value)) return null;
    const ok = util.get(value, "ok") orelse return false;
    return truthy(ok);
}

fn unsafePath(obs: ?Value) bool {
    for (COMPONENTS) |component| {
        const entry = configEntry(obs, component);
        const present = util.get(entry, "present") orelse continue;
        if (!truthy(present)) continue;
        const safe = util.get(entry, "safe") orelse continue;
        if (safe == .bool and !safe.bool) return true;
    }
    return false;
}

fn makeEvent(alloc: Allocator, event_type: []const u8, component: ?[]const u8, facts: ?Value) !Value {
    var event = util.objAlloc(alloc);
    try util.putInt(&event, "schemaVersion", SCHEMA_VERSION);
    try util.putStr(&event, "eventType", event_type);
    const label = if (component) |c| (if (c.len == 0) "agent" else c) else "agent";
    try util.putStr(&event, "component", label);
    try util.put(&event, "facts", facts orelse util.objAlloc(alloc));
    return event;
}

/// Deterministically ordered list of MEANINGFUL state-change events between two
/// consecutive safe observations (empty means "nothing meaningful changed").
pub fn deriveEvents(alloc: Allocator, previous: ?Value, current: Value) ![]Value {
    var events = std.array_list.Managed(Value).init(alloc);
    if (previous == null) {
        var facts = util.objAlloc(alloc);
        try util.putBool(&facts, "firstObservation", true);
        try events.append(try makeEvent(alloc, "baseline_observed", "agent", facts));
        return events.toOwnedSlice();
    }
    const prev = previous.?;

    // config fingerprint changes
    for (COMPONENTS) |component| {
        const prev_d = configDigest(prev, component);
        const curr_d = configDigest(current, component);
        if (util.eql(prev_d, curr_d)) continue;
        var facts = util.objAlloc(alloc);
        if (prev_d.len == 0) {
            try util.put(&facts, "previousConfigDigest", util.nul());
        } else {
            try util.putStr(&facts, "previousConfigDigest", prev_d);
        }
        if (curr_d.len == 0) {
            try util.put(&facts, "currentConfigDigest", util.nul());
        } else {
            try util.putStr(&facts, "currentConfigDigest", curr_d);
        }
        const name = try std.fmt.allocPrint(alloc, "{s}_config_changed", .{component});
        try events.append(try makeEvent(alloc, name, component, facts));
    }

    // validation transitions (only when both sides are known)
    for (PROBED_COMPONENTS) |component| {
        const prev_ok = validationState(prev, component);
        const curr_ok = validationState(current, component);
        if (prev_ok == null or curr_ok == null or prev_ok.? == curr_ok.?) continue;
        if (curr_ok.?) {
            const name = try std.fmt.allocPrint(alloc, "{s}_validation_recovered", .{component});
            try events.append(try makeEvent(alloc, name, component, null));
        } else {
            const name = try std.fmt.allocPrint(alloc, "{s}_validation_failed", .{component});
            const key = if (util.eql(component, "xray")) "xrayValidation" else "nginxValidation";
            const block = util.get(current, key) orelse util.nul();
            var facts = util.objAlloc(alloc);
            try util.put(&facts, "returnCode", util.get(block, "returnCode") orelse util.nul());
            try events.append(try makeEvent(alloc, name, component, facts));
        }
    }

    // service transitions (only when both sides are known)
    for (PROBED_COMPONENTS) |component| {
        const prev_ok = serviceState(prev, component);
        const curr_ok = serviceState(current, component);
        if (prev_ok == null or curr_ok == null or prev_ok.? == curr_ok.?) continue;
        const name = if (curr_ok.?)
            try std.fmt.allocPrint(alloc, "{s}_service_up", .{component})
        else
            try std.fmt.allocPrint(alloc, "{s}_service_down", .{component});
        try events.append(try makeEvent(alloc, name, component, null));
    }

    // unsafe path: record only a real transition, never a repeated same state
    const prev_unsafe = unsafePath(prev);
    const curr_unsafe = unsafePath(current);
    if (prev_unsafe != curr_unsafe) {
        var facts = util.objAlloc(alloc);
        try util.putBool(&facts, "unsafe", curr_unsafe);
        try events.append(try makeEvent(
            alloc,
            if (curr_unsafe) "unsafe_path_detected" else "unsafe_path_recovered",
            "agent",
            facts,
        ));
    }
    return events.toOwnedSlice();
}

fn putNullableBool(_: Allocator, obj: *Value, key: []const u8, value: ?bool) !void {
    if (value) |v| {
        try util.putBool(obj, key, v);
    } else {
        try util.put(obj, key, util.nul());
    }
}

/// Stable safe digest of the semantic state that drives event derivation.
/// Volatile fields (capturedAt, outputSha256, sizes, file counts) are excluded,
/// which is what makes a transition identity stable across crash/restart.
pub fn observationStateFingerprint(alloc: Allocator, obs: ?Value) ![]const u8 {
    const o = obs orelse return alloc.dupe(u8, "");
    var doc = util.objAlloc(alloc);
    try util.putStr(&doc, "xray", configDigest(o, "xray"));
    try util.putStr(&doc, "nginx", configDigest(o, "nginx"));
    try util.putStr(&doc, "install", configDigest(o, "install"));
    try putNullableBool(alloc, &doc, "xrayValidation", validationState(o, "xray"));
    try putNullableBool(alloc, &doc, "nginxValidation", validationState(o, "nginx"));
    try putNullableBool(alloc, &doc, "xrayService", serviceState(o, "xray"));
    try putNullableBool(alloc, &doc, "nginxService", serviceState(o, "nginx"));
    return alloc.dupe(u8, &(try util.digestHex(alloc, doc)));
}

/// Semantic identity of ONE event within an observer transition: independent of
/// sequence and append time, so the same real transition replays to the same id.
pub fn transitionEventId(
    alloc: Allocator,
    previous_state_digest: []const u8,
    current_state_digest: []const u8,
    event: Value,
) ![]const u8 {
    var doc = util.objAlloc(alloc);
    try util.putStr(&doc, "previousStateDigest", previous_state_digest);
    try util.putStr(&doc, "currentStateDigest", current_state_digest);
    try util.put(&doc, "eventType", util.get(event, "eventType") orelse util.nul());
    try util.put(&doc, "component", util.get(event, "component") orelse util.nul());
    try util.put(&doc, "facts", util.get(event, "facts") orelse util.nul());
    return alloc.dupe(u8, &(try util.digestHex(alloc, doc)));
}

// -------------------------------------------------------------- checkpoint

pub const Checkpoint = struct {
    previous_state_digest: []const u8,
    current_state_digest: []const u8,
    event_transition_ids: [][]const u8,
    current_observation: Value,
};

/// Load and fully validate the pending transition checkpoint.
///
/// Returns null ONLY when the checkpoint truly does not exist. A checkpoint that
/// exists but cannot be trusted (symlink, non-regular file, malformed JSON,
/// wrong schema, ill-typed fields, invalid digests, duplicate ids) fails closed:
/// its events may already be durable, so it must never be silently discarded.
pub fn loadCheckpoint(alloc: Allocator, path: []const u8) !?Checkpoint {
    const maybe_st = fs.statTry(path) catch return Error.CheckpointInvalid;
    const st = maybe_st orelse return null;
    if (linux.S.ISLNK(st.mode)) return Error.CheckpointSymlink;
    if (!linux.S.ISREG(st.mode)) return Error.CheckpointNotRegular;
    const bytes = fs.readFileAlloc(alloc, path, 16 * 1024 * 1024) catch return Error.CheckpointInvalid;
    const parsed = util.parse(alloc, bytes) catch return Error.CheckpointInvalid;
    const data = parsed.value;
    if (!util.isObj(data)) return Error.CheckpointInvalid;
    if ((util.getInt(data, "schemaVersion") orelse 0) != CHECKPOINT_SCHEMA_VERSION) return Error.CheckpointInvalid;
    const prev = util.getStr(data, "previousStateDigest") orelse return Error.CheckpointInvalid;
    if (prev.len != 0 and !isDigestHex(prev)) return Error.CheckpointInvalid;
    const current = util.getStr(data, "currentStateDigest") orelse return Error.CheckpointInvalid;
    if (!isDigestHex(current)) return Error.CheckpointInvalid;
    const current_obs = util.get(data, "currentObservation") orelse return Error.CheckpointInvalid;
    if (!util.isObj(current_obs)) return Error.CheckpointInvalid;
    const ids_value = util.get(data, "eventTransitionIds") orelse return Error.CheckpointInvalid;
    if (!util.isArr(ids_value) or ids_value.array.items.len == 0) return Error.CheckpointInvalid;
    var ids = try alloc.alloc([]const u8, ids_value.array.items.len);
    for (ids_value.array.items, 0..) |item, idx| {
        if (!util.isStr(item)) return Error.CheckpointInvalid;
        if (!isDigestHex(item.string)) return Error.CheckpointInvalid;
        for (ids[0..idx]) |seen| if (util.eql(seen, item.string)) return Error.CheckpointInvalid;
        ids[idx] = item.string;
    }
    return .{
        .previous_state_digest = prev,
        .current_state_digest = current,
        .event_transition_ids = ids,
        .current_observation = current_obs,
    };
}

fn writeCheckpoint(
    alloc: Allocator,
    path: []const u8,
    previous_fp: []const u8,
    current_fp: []const u8,
    ids: []const []const u8,
    current_observation: Value,
) !void {
    var doc = util.objAlloc(alloc);
    try util.putInt(&doc, "schemaVersion", CHECKPOINT_SCHEMA_VERSION);
    try util.putStr(&doc, "previousStateDigest", previous_fp);
    try util.putStr(&doc, "currentStateDigest", current_fp);
    var arr = util.arrAlloc(alloc);
    for (ids) |id| try util.append(&arr, .{ .string = id });
    try util.put(&doc, "eventTransitionIds", arr);
    try util.put(&doc, "currentObservation", current_observation);
    try fs.writeJson(alloc, path, doc, 0o640);
}

fn clearCheckpoint(path: []const u8) !void {
    const maybe_st = fs.statTry(path) catch return;
    if (maybe_st == null) return;
    try fs.unlinkStrict(path);
    try fs.fsyncDir(fs.dirname(path));
}

fn writeObservation(alloc: Allocator, path: []const u8, observation: Value) !void {
    try fs.writeJson(alloc, path, observation, 0o640);
}

/// Read the observation anchor. Malformed / non-object / non-regular content is
/// treated as absent; the transition code then fails closed if a checkpoint
/// requires the anchor to match a specific state fingerprint.
fn readObservationAnchor(alloc: Allocator, path: []const u8) ?Value {
    const st = (fs.statTry(path) catch return null) orelse return null;
    if (linux.S.ISLNK(st.mode) or !linux.S.ISREG(st.mode)) return null;
    const parsed = fs.readJson(alloc, path) catch return null;
    if (!util.isObj(parsed.value)) return null;
    return parsed.value;
}

fn diskFingerprint(alloc: Allocator, obs: ?Value) ![]const u8 {
    // Python: `observation_state_fingerprint(disk) if disk else ''` - an absent
    // OR empty observation anchor is the empty sentinel, not a digest.
    if (obs) |o| {
        if (util.isObj(o) and o.object.count() > 0) return observationStateFingerprint(alloc, o);
    }
    return alloc.dupe(u8, "");
}

fn injectEvent(alloc: Allocator, event: Value, transition_id: []const u8) !Value {
    var copy = try util.clone(alloc, event);
    try util.putStr(&copy, "transitionId", transition_id);
    return copy;
}

fn idsEqual(a: []const []const u8, b: []const []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| if (!util.eql(x, y)) return false;
    return true;
}

/// Test-only crash injection hook. Never set in production.
fn crashPoint(fault: ?[]const u8, point: []const u8) !void {
    const f = fault orelse return;
    if (util.eql(f, point)) return Error.TestInjectedCrash;
}

pub const CommitOutcome = struct {
    appended: usize,
    idempotent: usize,
    transition: bool,
};

/// Complete a pending observer transition from its durable checkpoint. Must run
/// BEFORE any new live state is committed, and always uses the safe projection
/// saved in the checkpoint (never the possibly-already-changed live state), so a
/// crash followed by live O0->O1->O2 still yields the correct chain.
pub fn recoverPendingTransition(
    alloc: Allocator,
    journal: *EventJournal,
    observation_path: []const u8,
    checkpoint_path: []const u8,
    fault: ?[]const u8,
) !?Value {
    const checkpoint = (try loadCheckpoint(alloc, checkpoint_path)) orelse return null;
    const current = checkpoint.current_observation;
    const current_fp = try observationStateFingerprint(alloc, current);
    if (!util.eql(current_fp, checkpoint.current_state_digest)) {
        return Error.CheckpointProjectionInconsistent;
    }
    const disk = readObservationAnchor(alloc, observation_path);
    const disk_fp = try diskFingerprint(alloc, disk);
    if (util.eql(disk_fp, checkpoint.current_state_digest)) {
        // Already fully committed (crash between the observation replace and the
        // checkpoint clear): verify every planned event is durable, then clear.
        for (checkpoint.event_transition_ids) |tid| {
            if (!try journal.hasTransition(tid)) return Error.CheckpointEventMissing;
        }
        try clearCheckpoint(checkpoint_path);
        return disk;
    }
    if (!util.eql(disk_fp, checkpoint.previous_state_digest)) {
        return Error.CheckpointPreviousMismatch;
    }
    const previous = disk;
    const previous_fp = disk_fp;
    const events = try deriveEvents(alloc, previous, current);
    var ids = try alloc.alloc([]const u8, events.len);
    for (events, 0..) |event, idx| {
        ids[idx] = try transitionEventId(alloc, previous_fp, current_fp, event);
    }
    if (!idsEqual(ids, checkpoint.event_transition_ids)) return Error.CheckpointIdsMismatch;
    for (events, ids) |event, tid| {
        if (try journal.hasTransition(tid)) continue;
        _ = try journal.appendEvent(try injectEvent(alloc, event, tid));
        try crashPoint(fault, "after-pending-event");
    }
    try crashPoint(fault, "before-pending-observation");
    try writeObservation(alloc, observation_path, current);
    try crashPoint(fault, "after-pending-observation");
    try clearCheckpoint(checkpoint_path);
    return current;
}

/// Commit the (previous -> current) observation transition exactly once: append
/// the derived events, then atomically replace the observation. A crash between
/// the two is recovered idempotently on restart (no lost, no duplicate event).
pub fn commitTransition(
    alloc: Allocator,
    journal: *EventJournal,
    observation_path: []const u8,
    checkpoint_path: []const u8,
    previous: ?Value,
    current: Value,
    fault: ?[]const u8,
) !CommitOutcome {
    const previous_fp = try observationStateFingerprint(alloc, previous);
    const current_fp = try observationStateFingerprint(alloc, current);
    const events = try deriveEvents(alloc, previous, current);
    var ids = try alloc.alloc([]const u8, events.len);
    for (events, 0..) |event, idx| {
        ids[idx] = try transitionEventId(alloc, previous_fp, current_fp, event);
    }
    const checkpoint = try loadCheckpoint(alloc, checkpoint_path);

    if (events.len == 0) {
        // No meaningful change. A leftover checkpoint is cleared only when the
        // observation already reflects the pending current (fully committed).
        if (checkpoint) |cp| {
            const disk = readObservationAnchor(alloc, observation_path);
            const disk_fp = try diskFingerprint(alloc, disk);
            if (!util.eql(disk_fp, cp.current_state_digest)) return Error.TransitionConflict;
        }
        try writeObservation(alloc, observation_path, current);
        try clearCheckpoint(checkpoint_path);
        return .{ .appended = 0, .idempotent = 0, .transition = false };
    }

    if (checkpoint) |cp| {
        // The SAME in-flight transition is resumed iff it matches the
        // fingerprints, the saved projection and the id plan.
        const saved_fp = try observationStateFingerprint(alloc, cp.current_observation);
        const same = util.eql(cp.previous_state_digest, previous_fp) and
            util.eql(cp.current_state_digest, current_fp) and
            util.eql(saved_fp, current_fp) and
            idsEqual(cp.event_transition_ids, ids);
        if (!same) return Error.TransitionConflict;
        var appended: usize = 0;
        var idempotent: usize = 0;
        for (events, ids) |event, tid| {
            if (try journal.hasTransition(tid)) {
                idempotent += 1;
                continue;
            }
            _ = try journal.appendEvent(try injectEvent(alloc, event, tid));
            appended += 1;
        }
        try crashPoint(fault, "before-observation-replace");
        try writeObservation(alloc, observation_path, current);
        try crashPoint(fault, "after-observation-replace");
        try clearCheckpoint(checkpoint_path);
        return .{ .appended = appended, .idempotent = idempotent, .transition = true };
    }

    // Fresh transition: persist the pending checkpoint FIRST, then every event,
    // then the observation anchor, then clear the checkpoint.
    try writeCheckpoint(alloc, checkpoint_path, previous_fp, current_fp, ids, current);
    try crashPoint(fault, "after-checkpoint");
    var appended: usize = 0;
    for (events, ids, 0..) |event, tid, idx| {
        _ = try journal.appendEvent(try injectEvent(alloc, event, tid));
        appended += 1;
        var buf: [32]u8 = undefined;
        const point = try std.fmt.bufPrint(&buf, "after-event-{d}", .{idx + 1});
        try crashPoint(fault, point);
    }
    try crashPoint(fault, "before-observation-replace");
    try writeObservation(alloc, observation_path, current);
    try crashPoint(fault, "after-observation-replace");
    try clearCheckpoint(checkpoint_path);
    return .{ .appended = appended, .idempotent = 0, .transition = true };
}

// ------------------------------------------------------------- observer lock

/// Cross-process mutex over the WHOLE observer transaction: acquired BEFORE
/// journal recovery and released only after the checkpoint is cleared, so two
/// observers can never interleave the exactly-once commit.
///
/// The lock file is a root-owned regular file created 0600 and opened with
/// O_NOFOLLOW: a pre-existing symlink fails closed instead of being followed.
/// Blocking with a bounded timeout; the kernel releases flock if the holder
/// dies, so a crashed observer cannot wedge later ones forever.
pub const ObserverLock = struct {
    fd: linux.fd_t,

    pub fn acquire(path: []const u8, timeout_ms: u64) !ObserverLock {
        try fs.mkdirp(fs.dirname(path));
        const f = try fs.createNoFollow(path, 0o600, false);
        var waited: u64 = 0;
        while (true) {
            const rc = linux.flock(f.fd, LOCK_EX | LOCK_NB);
            switch (linux.errno(rc)) {
                .SUCCESS => return .{ .fd = f.fd },
                .AGAIN, .ACCES => {
                    if (waited >= timeout_ms) {
                        f.close();
                        return Error.ObserverLockTimeout;
                    }
                    util.sleepMillis(LOCK_RETRY_SLEEP_MS);
                    waited += LOCK_RETRY_SLEEP_MS;
                },
                else => {
                    f.close();
                    return fs.FsError.Io;
                },
            }
        }
    }

    pub fn release(self: *ObserverLock) void {
        _ = linux.flock(self.fd, LOCK_UN);
        _ = linux.close(self.fd);
    }
};

// --------------------------------------------------------------- transaction

/// One complete observer run: capture the safe observation, then commit the
/// transition (recover -> derive -> journal append -> observation replace ->
/// checkpoint clear) and the route-topology projection under one mutex.
pub fn observeTransaction(alloc: Allocator, paths: Paths) !Value {
    const data = try buildObservation(alloc, paths);

    var lock = try ObserverLock.acquire(paths.observer_lock, DEFAULT_OBSERVER_LOCK_TIMEOUT_MS);
    defer lock.release();

    var journal = EventJournal.init(alloc, paths.history, SEGMENT_BYTES, TOTAL_BYTES);
    _ = try journal.recover();

    const checkpoint_path = try paths.checkpoint(alloc);
    // CRITICAL recovery ordering: FIRST complete any pending transition from its
    // durable checkpoint (using the safe projection saved there), THEN use the
    // live state for a new transition.
    var previous: ?Value = null;
    if (try recoverPendingTransition(alloc, &journal, paths.out, checkpoint_path, null)) |recovered| {
        previous = recovered;
    } else {
        previous = readObservationAnchor(alloc, paths.out);
    }
    _ = try commitTransition(alloc, &journal, paths.out, checkpoint_path, previous, data, null);

    // The safe topology projection is written atomically (0640) under the SAME
    // mutex so topology and observation are captured consistently. The parent
    // status directory (setgid 2750) is provisioned by the installer.
    try fs.writeJson(alloc, paths.route_topology, try routeTopologyProjection(alloc, paths), 0o640);
    return data;
}

// ------------------------------------------------------------------- tests

const testing = std.testing;

fn te(alloc: Allocator, i: i64) !Value {
    var facts = util.objAlloc(alloc);
    try util.putInt(&facts, "i", i);
    return makeEvent(alloc, "xray_config_changed", "xray", facts);
}

/// A safe observation whose semantic state is controllable per component
/// (mirrors the `_obs` helper of the Python transition fault matrix).
fn testObservation(
    alloc: Allocator,
    xray_sha: []const u8,
    xray_ok: bool,
    xray_svc: bool,
) !Value {
    var obs = util.objAlloc(alloc);
    try util.putInt(&obs, "schemaVersion", 1);
    try util.putInt(&obs, "capturedAtEpochSeconds", 1000);
    for ([_][]const u8{ "xrayConfig", "nginxConfig" }) |key| {
        var entry = util.objAlloc(alloc);
        try util.putBool(&entry, "present", true);
        try util.putBool(&entry, "safe", true);
        try util.putStr(&entry, "sha256", xray_sha);
        try util.put(&obs, key, entry);
    }
    var install = util.objAlloc(alloc);
    try util.putBool(&install, "present", false);
    try util.put(&obs, "installConfig", install);
    for ([_][]const u8{ "xrayValidation", "nginxValidation" }) |key| {
        var entry = util.objAlloc(alloc);
        try util.putBool(&entry, "ok", xray_ok);
        try util.put(&obs, key, entry);
    }
    var services = util.objAlloc(alloc);
    for ([_][]const u8{ "xray", "nginx" }) |key| {
        var entry = util.objAlloc(alloc);
        try util.putBool(&entry, "ok", xray_svc);
        try util.put(&services, key, entry);
    }
    try util.put(&obs, "services", services);
    return obs;
}

fn appendPartial(path: []const u8) !void {
    const f = try fs.openAppendNoFollow(path, 0o640);
    defer f.close();
    try f.writeAll("{\"partial\": true");
    try f.sync();
}

fn symlinkTo(alloc: Allocator, target: []const u8, link: []const u8) !void {
    const ztarget = try alloc.allocSentinel(u8, target.len, 0);
    @memcpy(ztarget[0..target.len], target);
    const zlink = try alloc.allocSentinel(u8, link.len, 0);
    @memcpy(zlink[0..link.len], link);
    const rc = linux.symlinkat(ztarget.ptr, linux.AT.FDCWD, zlink.ptr);
    if (linux.errno(rc) != .SUCCESS) return fs.FsError.Io;
}

fn segmentFiles(alloc: Allocator, root: []const u8) ![][]u8 {
    var out = std.array_list.Managed([]u8).init(alloc);
    const names = try fs.listNames(alloc, root);
    for (names) |name| {
        if (util.startsWith(name, "events-") and util.endsWith(name, ".jsonl")) try out.append(name);
    }
    std.mem.sort([]u8, out.items, {}, struct {
        fn lt(_: void, x: []u8, y: []u8) bool {
            return std.mem.lessThan(u8, x, y);
        }
    }.lt);
    return out.toOwnedSlice();
}

test "journal append, reopen recovery and meta reconciliation" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    _ = util.setScratch(a);
    defer _ = util.setScratch(null);
    var tmp = try util.TestTmp.init("journal-reopen");
    defer tmp.deinit();
    const root = try std.fmt.allocPrint(a, "{s}/history", .{tmp.path});

    var journal = EventJournal.init(a, root, SEGMENT_BYTES, TOTAL_BYTES);
    const empty = try journal.recover();
    try testing.expectEqual(@as(i64, 1), empty.next_sequence);
    try testing.expectEqual(@as(i64, 1), empty.next_segment);

    var i: i64 = 0;
    while (i < 3) : (i += 1) {
        const written = try journal.appendEvent(try te(a, i));
        try testing.expectEqual(i + 1, util.getInt(written, "sequence").?);
        try testing.expect(isDigestHex(util.getStr(written, "eventId").?));
    }

    // A fresh writer must recover the same state from the segments alone.
    var reopened = EventJournal.init(a, root, SEGMENT_BYTES, TOTAL_BYTES);
    const state = try reopened.recover();
    try testing.expectEqual(@as(i64, 4), state.next_sequence);
    try testing.expectEqual(@as(i64, 2), state.next_segment);
    const events = try reopened.read(null);
    try testing.expectEqual(@as(usize, 3), events.len);
    for (events, 0..) |event, idx| {
        try testing.expectEqual(@as(i64, @intCast(idx + 1)), util.getInt(event, "sequence").?);
    }
    try testing.expectEqualStrings("xray_config_changed", util.getStr(events[0], "eventType").?);
    try testing.expectEqualStrings("xray", util.getStr(events[0], "component").?);
    try testing.expectEqualStrings("{\"i\":0}", try util.canonicalAlloc(a, util.get(events[0], "facts").?));
}

test "journal aggregates into the active segment and rotates exactly once" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    _ = util.setScratch(a);
    defer _ = util.setScratch(null);
    var tmp = try util.TestTmp.init("journal-segment");
    defer tmp.deinit();
    const root = try std.fmt.allocPrint(a, "{s}/history", .{tmp.path});
    const seg_bytes: u64 = 900;

    var journal = EventJournal.init(a, root, seg_bytes, TOTAL_BYTES);
    _ = try journal.recover();
    const first = try journal.appendEvent(try te(a, 0));
    _ = first;
    const seg1 = try std.fmt.allocPrint(a, "{s}/events-000001.jsonl", .{root});
    const line_len = (try fs.statNoFollow(seg1)).size;

    var n: i64 = 1;
    while (true) {
        const size = (try fs.statNoFollow(seg1)).size;
        if (size + line_len > seg_bytes) break;
        _ = try journal.appendEvent(try te(a, n));
        n += 1;
    }
    const before = (try segmentFiles(a, root)).len;
    try testing.expectEqual(@as(usize, 1), before);

    _ = try journal.appendEvent(try te(a, n)); // rotates exactly once
    try testing.expectEqual(before + 1, (try segmentFiles(a, root)).len);
    _ = try journal.appendEvent(try te(a, n + 1)); // reuses the new active segment
    try testing.expectEqual(before + 1, (try segmentFiles(a, root)).len);

    // Restart must reuse a not-yet-full active segment, never one-per-event.
    var reopened = EventJournal.init(a, root, seg_bytes, TOTAL_BYTES);
    _ = try reopened.appendEvent(try te(a, n + 2));
    try testing.expectEqual(before + 1, (try segmentFiles(a, root)).len);
    try testing.expectEqual(@as(usize, @intCast(n + 3)), (try reopened.read(null)).len);
}

test "journal total bound evicts only the oldest closed segments" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    _ = util.setScratch(a);
    defer _ = util.setScratch(null);
    var tmp = try util.TestTmp.init("journal-bound");
    defer tmp.deinit();
    const root = try std.fmt.allocPrint(a, "{s}/history", .{tmp.path});

    var journal = EventJournal.init(a, root, 400, 800);
    _ = try journal.recover();
    var i: i64 = 0;
    while (i < 30) : (i += 1) _ = try journal.appendEvent(try te(a, i));

    const names = try segmentFiles(a, root);
    try testing.expect(names.len > 1);
    try testing.expect(try journal.totalSize() <= 800);
    const events = try journal.read(null);
    try testing.expect(events.len > 0);
    var prev: i64 = 0;
    for (events) |event| {
        const seq = util.getInt(event, "sequence").?;
        try testing.expect(seq > prev);
        prev = seq;
    }
    // The surviving events are a continuous suffix of the committed history.
    try testing.expectEqual(util.getInt(events[events.len - 1], "sequence").?, @as(i64, 30));
    // The newly written (active) segment is never a rollover victim.
    try testing.expect((try fs.existsStrict(try std.fmt.allocPrint(a, "{s}/{s}", .{ root, names[names.len - 1] }))));
}

test "journal truncates a torn tail on the newest segment" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    _ = util.setScratch(a);
    defer _ = util.setScratch(null);
    var tmp = try util.TestTmp.init("journal-torn");
    defer tmp.deinit();
    const root = try std.fmt.allocPrint(a, "{s}/history", .{tmp.path});

    var journal = EventJournal.init(a, root, SEGMENT_BYTES, TOTAL_BYTES);
    _ = try journal.recover();
    var i: i64 = 0;
    while (i < 5) : (i += 1) _ = try journal.appendEvent(try te(a, i));
    const newest = (try segmentFiles(a, root))[0];
    try appendPartial(try std.fmt.allocPrint(a, "{s}/{s}", .{ root, newest }));

    var reopened = EventJournal.init(a, root, SEGMENT_BYTES, TOTAL_BYTES);
    const state = try reopened.recover();
    try testing.expect(state.truncated_tail);
    try testing.expectEqual(@as(usize, 5), (try reopened.read(null)).len);
    // the torn bytes are really gone and the sequence continues
    const raw = try fs.readFileAlloc(a, try std.fmt.allocPrint(a, "{s}/{s}", .{ root, newest }), 1 << 20);
    try testing.expect(!util.endsWith(raw, "{\"partial\": true"));
    const next = try reopened.appendEvent(try te(a, 5));
    try testing.expectEqual(@as(i64, 6), util.getInt(next, "sequence").?);
}

test "journal fails closed on a torn historical segment" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    _ = util.setScratch(a);
    defer _ = util.setScratch(null);
    var tmp = try util.TestTmp.init("journal-historical-torn");
    defer tmp.deinit();
    const root = try std.fmt.allocPrint(a, "{s}/history", .{tmp.path});

    var journal = EventJournal.init(a, root, 400, TOTAL_BYTES);
    _ = try journal.recover();
    var i: i64 = 0;
    while (i < 10) : (i += 1) _ = try journal.appendEvent(try te(a, i));
    try testing.expect((try segmentFiles(a, root)).len > 1);
    const oldest = try std.fmt.allocPrint(a, "{s}/events-000001.jsonl", .{root});
    try appendPartial(oldest);

    var reopened = EventJournal.init(a, root, 400, TOTAL_BYTES);
    try testing.expectError(Error.JournalCorrupt, reopened.recover());
    // historical evidence must never be truncated by the failing writer
    const raw = try fs.readFileAlloc(a, oldest, 1 << 20);
    try testing.expect(util.endsWith(raw, "{\"partial\": true"));

    var reader = EventJournal.init(a, root, 400, TOTAL_BYTES);
    reader.read_only = true;
    try testing.expectError(Error.JournalCorrupt, reader.read(null));
}

test "journal fails closed on a corrupt complete line and on a symlink segment" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    _ = util.setScratch(a);
    defer _ = util.setScratch(null);
    var tmp = try util.TestTmp.init("journal-corrupt");
    defer tmp.deinit();
    const root = try std.fmt.allocPrint(a, "{s}/history", .{tmp.path});

    var journal = EventJournal.init(a, root, SEGMENT_BYTES, TOTAL_BYTES);
    _ = try journal.recover();
    _ = try journal.appendEvent(try te(a, 0));
    _ = try journal.appendEvent(try te(a, 1));
    const seg = try std.fmt.allocPrint(a, "{s}/events-000001.jsonl", .{root});

    // A complete line whose eventId no longer matches its payload: fail closed.
    const raw = try fs.readFileAlloc(a, seg, 1 << 20);
    const at = std.mem.indexOf(u8, raw, "\"eventType\":\"xray_config_changed\"").?;
    const tampered = try a.dupe(u8, raw);
    tampered[at + "\"eventType\":\"xray_config_chang".len] = 'X';
    try fs.writeAtomic(seg, tampered, 0o640);
    var reopened = EventJournal.init(a, root, SEGMENT_BYTES, TOTAL_BYTES);
    try testing.expectError(Error.JournalCorrupt, reopened.recover());

    // A symlinked segment is never trusted (fail closed, never followed).
    var tmp2 = try util.TestTmp.init("journal-symlink");
    defer tmp2.deinit();
    const root2 = try std.fmt.allocPrint(a, "{s}/history", .{tmp2.path});
    try fs.mkdirp(root2);
    var outside = try util.TestTmp.init("journal-symlink-target");
    defer outside.deinit();
    const target = try std.fmt.allocPrint(a, "{s}/events-000001.jsonl", .{outside.path});
    try fs.writeAtomic(target, "x\n", 0o640);
    const link = try std.fmt.allocPrint(a, "{s}/events-000001.jsonl", .{root2});
    try symlinkTo(a, target, link);
    var symlinked = EventJournal.init(a, root2, SEGMENT_BYTES, TOTAL_BYTES);
    try testing.expectError(Error.JournalSymlink, symlinked.recover());
}

test "summary fails closed on symlinks, special files and unreadable trees" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    _ = util.setScratch(a);
    defer _ = util.setScratch(null);
    var tmp = try util.TestTmp.init("summary");
    defer tmp.deinit();

    const missing = try std.fmt.allocPrint(a, "{s}/nope", .{tmp.path});
    const absent = try summary(a, missing);
    try testing.expectEqual(false, util.getBool(absent, "present").?);
    try testing.expect(util.get(absent, "safe") == null);

    // regular file: content digest + size
    const file = try std.fmt.allocPrint(a, "{s}/config.json", .{tmp.path});
    try fs.writeAtomic(file, "{\"a\":1}\n", 0o640);
    const file_sum = try summary(a, file);
    try testing.expectEqual(true, util.getBool(file_sum, "safe").?);
    try testing.expectEqualStrings(&util.sha256Hex("{\"a\":1}\n"), util.getStr(file_sum, "sha256").?);
    try testing.expectEqual(@as(i64, 8), util.getInt(file_sum, "size").?);

    // clean directory tree: deterministic tree digest + file count
    const tree = try std.fmt.allocPrint(a, "{s}/nginx", .{tmp.path});
    try fs.mkdirp(try std.fmt.allocPrint(a, "{s}/sites", .{tree}));
    try fs.writeAtomic(try std.fmt.allocPrint(a, "{s}/a.conf", .{tree}), "server {}", 0o640);
    try fs.writeAtomic(try std.fmt.allocPrint(a, "{s}/sites/b.conf", .{tree}), "server {}", 0o640);
    const tree_sum = try summary(a, tree);
    try testing.expectEqual(true, util.getBool(tree_sum, "safe").?);
    try testing.expectEqual(@as(i64, 2), util.getInt(tree_sum, "files").?);
    try testing.expect(isDigestHex(util.getStr(tree_sum, "treeSha256").?));
    const again = try summary(a, tree);
    try testing.expectEqualStrings(
        util.getStr(tree_sum, "treeSha256").?,
        util.getStr(again, "treeSha256").?,
    );

    // nested file symlink / dangling symlink / directory symlink
    try symlinkTo(a, "/etc/shadow", try std.fmt.allocPrint(a, "{s}/leak.conf", .{tree}));
    const leaky = try summary(a, tree);
    try testing.expectEqual(false, util.getBool(leaky, "safe").?);
    try testing.expectEqual(true, util.getBool(leaky, "present").?);
    try testing.expect(util.get(leaky, "treeSha256") == null);

    const dir_link_tree = try std.fmt.allocPrint(a, "{s}/linked", .{tmp.path});
    try fs.mkdirp(dir_link_tree);
    try symlinkTo(a, tree, try std.fmt.allocPrint(a, "{s}/sites-enabled", .{dir_link_tree}));
    try testing.expectEqual(false, util.getBool(try summary(a, dir_link_tree), "safe").?);

    // top-level symlink (even a dangling one) is unsafe, never followed
    const top_link = try std.fmt.allocPrint(a, "{s}/top-link", .{tmp.path});
    try symlinkTo(a, "/nonexistent/missing", top_link);
    try testing.expectEqual(false, util.getBool(try summary(a, top_link), "safe").?);

    // special file (fifo) inside the tree fails closed
    const fifo_tree = try std.fmt.allocPrint(a, "{s}/fifo", .{tmp.path});
    try fs.mkdirp(fifo_tree);
    const fifo_plain = try std.fmt.allocPrint(a, "{s}/pipe.conf", .{fifo_tree});
    const fifo = try a.allocSentinel(u8, fifo_plain.len, 0);
    @memcpy(fifo[0..fifo_plain.len], fifo_plain);
    _ = std.os.linux.mknodat(linux.AT.FDCWD, fifo.ptr, 0o10644, 0);
    try testing.expectEqual(false, util.getBool(try summary(a, fifo_tree), "safe").?);
}

test "summary digest order matches Python sorted(rglob('*')) part-wise order" {
    // 'a' < 'a/b' < 'a-b' < 'a-x': a flat string sort would order 'a-b' before
    // 'a/b', so the tree digest must use component-wise path ordering.
    try testing.expect(pathOrder("a", "a/b") == .lt);
    try testing.expect(pathOrder("a/b", "a-b") == .lt);
    try testing.expect(pathOrder("a-b", "a-x") == .lt);
    try testing.expect(pathOrder("sites/a.conf", "sites/b.conf") == .lt);
    try testing.expect(pathOrder("sites", "sites/a.conf") == .lt);
}

fn readJsonValue(alloc: Allocator, path: []const u8) !Value {
    const parsed = try fs.readJson(alloc, path);
    return parsed.value;
}

fn countEvents(events: []Value, event_type: []const u8) usize {
    var n: usize = 0;
    for (events) |event| {
        if (util.getStr(event, "eventType")) |t| {
            if (util.eql(t, event_type)) n += 1;
        }
    }
    return n;
}

test "transition commits the baseline exactly once across a crash" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    _ = util.setScratch(a);
    defer _ = util.setScratch(null);
    var tmp = try util.TestTmp.init("transition-baseline");
    defer tmp.deinit();
    const root = try std.fmt.allocPrint(a, "{s}/history", .{tmp.path});
    const out = try std.fmt.allocPrint(a, "{s}/status/xray-observation.json", .{tmp.path});
    const checkpoint = try std.fmt.allocPrint(a, "{s}/status/{s}", .{ tmp.path, CHECKPOINT_NAME });

    var journal = EventJournal.init(a, root, SEGMENT_BYTES, TOTAL_BYTES);
    _ = try journal.recover();
    const baseline = try testObservation(a, "A", true, true);

    // crash right after the checkpoint is durable: no event, no observation yet
    try testing.expectError(
        Error.TestInjectedCrash,
        commitTransition(a, &journal, out, checkpoint, null, baseline, "after-checkpoint"),
    );
    try testing.expect(try fs.existsStrict(checkpoint));
    try testing.expectEqual(@as(usize, 0), (try journal.read(null)).len);
    try testing.expect(!try fs.existsStrict(out));

    const outcome = try commitTransition(a, &journal, out, checkpoint, null, baseline, null);
    try testing.expectEqual(@as(usize, 1), outcome.appended);
    try testing.expectEqual(@as(usize, 0), outcome.idempotent);
    try testing.expect(outcome.transition);
    const events = try journal.read(null);
    try testing.expectEqual(@as(usize, 1), events.len);
    try testing.expectEqualStrings("baseline_observed", util.getStr(events[0], "eventType").?);
    try testing.expectEqualStrings("agent", util.getStr(events[0], "component").?);
    try testing.expectEqual(true, util.getBool(util.get(events[0], "facts").?, "firstObservation").?);
    try testing.expect(!try fs.existsStrict(checkpoint));
}

test "transition is exactly-once when the observation replace crashes" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    _ = util.setScratch(a);
    defer _ = util.setScratch(null);
    var tmp = try util.TestTmp.init("transition-exactly-once");
    defer tmp.deinit();
    const root = try std.fmt.allocPrint(a, "{s}/history", .{tmp.path});
    const out = try std.fmt.allocPrint(a, "{s}/status/xray-observation.json", .{tmp.path});
    const checkpoint = try std.fmt.allocPrint(a, "{s}/status/{s}", .{ tmp.path, CHECKPOINT_NAME });

    var journal = EventJournal.init(a, root, SEGMENT_BYTES, TOTAL_BYTES);
    _ = try journal.recover();
    const o0 = try testObservation(a, "A", true, true);
    const o1 = try testObservation(a, "B", false, false);
    try writeObservation(a, out, o0);

    // 6 events: xray/nginx config changed, validation failed, service down
    try testing.expectError(
        Error.TestInjectedCrash,
        commitTransition(a, &journal, out, checkpoint, o0, o1, "before-observation-replace"),
    );
    const committed = try journal.read(null);
    try testing.expectEqual(@as(usize, 6), committed.len);
    try testing.expectEqual(@as(usize, 1), countEvents(committed, "xray_config_changed"));
    try testing.expectEqual(@as(usize, 1), countEvents(committed, "xray_validation_failed"));
    try testing.expectEqual(@as(usize, 1), countEvents(committed, "xray_service_down"));
    // the observation anchor is still the previous state
    try testing.expectEqualStrings(
        "A",
        util.getStr(util.get(try readJsonValue(a, out), "xrayConfig").?, "sha256").?,
    );

    // restart resumes the SAME in-flight transition: no duplicate event
    const resumed = try commitTransition(a, &journal, out, checkpoint, o0, o1, null);
    try testing.expectEqual(@as(usize, 0), resumed.appended);
    try testing.expectEqual(@as(usize, 6), resumed.idempotent);
    try testing.expect(resumed.transition);
    try testing.expectEqual(@as(usize, 6), (try journal.read(null)).len);
    try testing.expectEqualStrings(
        "B",
        util.getStr(util.get(try readJsonValue(a, out), "xrayConfig").?, "sha256").?,
    );
    try testing.expect(!try fs.existsStrict(checkpoint));
}

test "recovery completes a pending transition before the live state is committed" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    _ = util.setScratch(a);
    defer _ = util.setScratch(null);
    var tmp = try util.TestTmp.init("transition-pending");
    defer tmp.deinit();
    const root = try std.fmt.allocPrint(a, "{s}/history", .{tmp.path});
    const out = try std.fmt.allocPrint(a, "{s}/status/xray-observation.json", .{tmp.path});
    const checkpoint = try std.fmt.allocPrint(a, "{s}/status/{s}", .{ tmp.path, CHECKPOINT_NAME });

    var journal = EventJournal.init(a, root, SEGMENT_BYTES, TOTAL_BYTES);
    _ = try journal.recover();
    const o0 = try testObservation(a, "A", true, true);
    const o1 = try testObservation(a, "B", false, false);
    const o2 = try testObservation(a, "C", false, false);
    try writeObservation(a, out, o0);

    try testing.expectError(
        Error.TestInjectedCrash,
        commitTransition(a, &journal, out, checkpoint, o0, o1, "before-observation-replace"),
    );
    // The host changed while the observer was down: recovery must use the
    // checkpoint projection (O1), never the live O2.
    const recovered = (try recoverPendingTransition(a, &journal, out, checkpoint, null)).?;
    try testing.expectEqualStrings(
        try observationStateFingerprint(a, o1),
        try observationStateFingerprint(a, recovered),
    );
    try testing.expectEqual(@as(usize, 6), (try journal.read(null)).len);

    // THEN process the live O2 as O1 -> O2 (only the config digest changed).
    const outcome = try commitTransition(a, &journal, out, checkpoint, recovered, o2, null);
    try testing.expect(outcome.transition);
    try testing.expectEqual(@as(usize, 2), outcome.appended);
    const events = try journal.read(null);
    try testing.expectEqual(@as(usize, 2), countEvents(events, "xray_config_changed"));
    try testing.expectEqual(@as(usize, 1), countEvents(events, "xray_validation_failed"));
    try testing.expectEqual(@as(usize, 1), countEvents(events, "xray_service_down"));
    var seen_ids = std.array_list.Managed([]const u8).init(a);
    for (events) |event| {
        const tid = util.getStr(event, "transitionId").?;
        for (seen_ids.items) |other| try testing.expect(!util.eql(tid, other));
        try seen_ids.append(tid);
    }
    try testing.expect(!try fs.existsStrict(checkpoint));
}

test "recovery fails closed on a tampered, malformed or symlinked checkpoint" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    _ = util.setScratch(a);
    defer _ = util.setScratch(null);
    var tmp = try util.TestTmp.init("transition-checkpoint");
    defer tmp.deinit();
    const root = try std.fmt.allocPrint(a, "{s}/history", .{tmp.path});
    const out = try std.fmt.allocPrint(a, "{s}/status/xray-observation.json", .{tmp.path});
    const checkpoint = try std.fmt.allocPrint(a, "{s}/status/{s}", .{ tmp.path, CHECKPOINT_NAME });

    var journal = EventJournal.init(a, root, SEGMENT_BYTES, TOTAL_BYTES);
    _ = try journal.recover();
    const o0 = try testObservation(a, "A", true, true);
    const o1 = try testObservation(a, "B", false, false);
    try writeObservation(a, out, o0);
    try testing.expectError(
        Error.TestInjectedCrash,
        commitTransition(a, &journal, out, checkpoint, o0, o1, "before-observation-replace"),
    );

    // tampered id plan (still structurally valid 64-hex ids)
    const text = try fs.readFileAlloc(a, checkpoint, 1 << 20);
    var doc = (try util.parse(a, text)).value;
    var ids = util.arrAlloc(a);
    var fake: [64]u8 = undefined;
    @memset(&fake, 'f');
    try util.append(&ids, .{ .string = try a.dupe(u8, &fake) });
    try util.put(&doc, "eventTransitionIds", ids);
    try fs.writeJson(a, checkpoint, doc, 0o640);
    try testing.expectError(
        Error.CheckpointIdsMismatch,
        recoverPendingTransition(a, &journal, out, checkpoint, null),
    );
    // fail closed: journal, observation and checkpoint untouched
    try testing.expectEqual(@as(usize, 6), (try journal.read(null)).len);
    try testing.expectEqualStrings(
        "A",
        util.getStr(util.get(try readJsonValue(a, out), "xrayConfig").?, "sha256").?,
    );
    try testing.expect(try fs.existsStrict(checkpoint));

    // malformed JSON
    try fs.writeAtomic(checkpoint, "{not json", 0o640);
    try testing.expectError(Error.CheckpointInvalid, loadCheckpoint(a, checkpoint));

    // wrong schema version
    try fs.writeAtomic(checkpoint, "{\"schemaVersion\":1}", 0o640);
    try testing.expectError(Error.CheckpointInvalid, loadCheckpoint(a, checkpoint));

    // a directory is not a legal checkpoint
    fs.unlink(checkpoint);
    try fs.mkdirp(checkpoint);
    try testing.expectError(Error.CheckpointNotRegular, loadCheckpoint(a, checkpoint));

    // a symlink checkpoint is never followed
    const target = try std.fmt.allocPrint(a, "{s}/elsewhere.json", .{tmp.path});
    try fs.writeAtomic(target, "{\"schemaVersion\":2}", 0o640);
    const link = try std.fmt.allocPrint(a, "{s}/status/{s}", .{ tmp.path, CHECKPOINT_NAME });
    try fs.removeTree(link);
    try symlinkTo(a, target, link);
    try testing.expectError(Error.CheckpointSymlink, loadCheckpoint(a, link));
}

test "recovery completes a pending baseline transition from an empty anchor" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    _ = util.setScratch(a);
    defer _ = util.setScratch(null);
    var tmp = try util.TestTmp.init("transition-pending-baseline");
    defer tmp.deinit();
    const root = try std.fmt.allocPrint(a, "{s}/history", .{tmp.path});
    const out = try std.fmt.allocPrint(a, "{s}/status/xray-observation.json", .{tmp.path});
    const checkpoint = try std.fmt.allocPrint(a, "{s}/status/{s}", .{ tmp.path, CHECKPOINT_NAME });

    var journal = EventJournal.init(a, root, SEGMENT_BYTES, TOTAL_BYTES);
    _ = try journal.recover();
    const baseline = try testObservation(a, "A", true, true);

    // Crash after the checkpoint was written: no anchor, no event yet. The
    // restarted observer must complete this transition from the checkpoint.
    try testing.expectError(
        Error.TestInjectedCrash,
        commitTransition(a, &journal, out, checkpoint, null, baseline, "after-checkpoint"),
    );
    try testing.expect(!try fs.existsStrict(out));
    try testing.expectEqual(@as(usize, 0), (try journal.read(null)).len);

    const recovered = (try recoverPendingTransition(a, &journal, out, checkpoint, null)).?;
    try testing.expectEqualStrings(
        try observationStateFingerprint(a, baseline),
        try observationStateFingerprint(a, recovered),
    );
    const events = try journal.read(null);
    try testing.expectEqual(@as(usize, 1), events.len);
    try testing.expectEqualStrings("baseline_observed", util.getStr(events[0], "eventType").?);
    try testing.expect(try fs.existsStrict(out));
    try testing.expect(!try fs.existsStrict(checkpoint));
    // the pending transition is gone: a second recovery is a no-op
    try testing.expectEqual(@as(?Value, null), try recoverPendingTransition(a, &journal, out, checkpoint, null));
    try testing.expectEqual(@as(usize, 1), (try journal.read(null)).len);
}

test "route topology projection fails closed on a missing or unparseable config" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    _ = util.setScratch(a);
    defer _ = util.setScratch(null);
    var tmp = try util.TestTmp.init("topology-empty");
    defer tmp.deinit();
    const root = try std.fmt.allocPrint(a, "{s}/root", .{tmp.path});
    var paths = Paths{
        .root = root,
        .rill_config = try std.fmt.allocPrint(a, "{s}/rill.json", .{tmp.path}),
        .out = try std.fmt.allocPrint(a, "{s}/status.json", .{tmp.path}),
        .route_topology = try std.fmt.allocPrint(a, "{s}/topology.json", .{tmp.path}),
        .generation_file = try std.fmt.allocPrint(a, "{s}/generation", .{tmp.path}),
        .history = try std.fmt.allocPrint(a, "{s}/history", .{tmp.path}),
        .observer_lock = try std.fmt.allocPrint(a, "{s}/.lock", .{tmp.path}),
    };

    const absent = try routeTopologyProjection(a, paths);
    try testing.expectEqual(@as(i64, 2), util.getInt(absent, "schemaVersion").?);
    try testing.expectEqual(@as(i64, 0), util.getInt(absent, "routingRulesCount").?);
    try testing.expectEqual(@as(usize, 0), util.get(absent, "rules").?.array.items.len);
    try testing.expectEqual(@as(i64, 0), util.getInt(absent, "configurationGeneration").?);
    try testing.expectEqualStrings("", util.getStr(absent, "wholeConfigSha256").?);
    try testing.expectEqual(
        @as(usize, 0),
        util.get(util.get(absent, "managedRouteIntent").?, "managedRules").?.array.items.len,
    );

    // Unparseable config: EMPTY rule set, but the whole-file digest is still
    // bound to the bytes actually on disk (the projection never guesses).
    const config = try paths.xrayConfig(a);
    try fs.writeAtomic(config, "{not-json", 0o640);
    try fs.writeAtomic(paths.generation_file, "7\n", 0o640);
    const broken = try routeTopologyProjection(a, paths);
    try testing.expectEqual(@as(i64, 0), util.getInt(broken, "routingRulesCount").?);
    try testing.expectEqual(@as(usize, 0), util.get(broken, "rules").?.array.items.len);
    try testing.expectEqual(@as(i64, 7), util.getInt(broken, "configurationGeneration").?);
    try testing.expectEqualStrings(
        &util.sha256Hex("{not-json"),
        util.getStr(broken, "wholeConfigSha256").?,
    );
}

test "route topology projection digests rules, generation and managed intent" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    _ = util.setScratch(a);
    defer _ = util.setScratch(null);
    var tmp = try util.TestTmp.init("topology-live");
    defer tmp.deinit();
    const root = try std.fmt.allocPrint(a, "{s}/root", .{tmp.path});
    var paths = Paths{
        .root = root,
        .rill_config = try std.fmt.allocPrint(a, "{s}/rill.json", .{tmp.path}),
        .out = try std.fmt.allocPrint(a, "{s}/status.json", .{tmp.path}),
        .route_topology = try std.fmt.allocPrint(a, "{s}/topology.json", .{tmp.path}),
        .generation_file = try std.fmt.allocPrint(a, "{s}/generation", .{tmp.path}),
        .history = try std.fmt.allocPrint(a, "{s}/history", .{tmp.path}),
        .observer_lock = try std.fmt.allocPrint(a, "{s}/.lock", .{tmp.path}),
    };
    const config_body =
        \\{"routing":{"rules":[
        \\{"type":"field","domain":["user.example.com"],"outboundTag":"direct"},
        \\{"tag":"rill-managed-a1b2c3","type":"field","domain":["managed.example.com"],"outboundTag":"proxy"},
        \\{"id":"a92f8c9f-0f4f-4b7c-9d3a-7f8a9b0c1d2e","privateKey":"6KzhM9OBsZ0T9c7Vhx4N2mFpR1QvJ5tW8yXbL3eDcG","shortId":"abcdef0123456789","protocol":"reality"}]}}
    ;
    try fs.writeAtomic(try paths.xrayConfig(a), config_body, 0o640);
    try fs.writeAtomic(paths.generation_file, "7\n", 0o640);
    try fs.writeAtomic(
        paths.rill_config,
        "{\"managedRouteIntent\":{\"managedRules\":[{\"managedRuleId\":\"mr-1\",\"selectorType\":\"domain\",\"selectorValue\":[\"managed.example.com\"],\"outboundTag\":\"proxy\"},{\"selectorType\":\"user\",\"selectorValue\":[\"secret\"],\"outboundTag\":\"proxy\"}]}}",
        0o640,
    );

    const proj = try routeTopologyProjection(a, paths);
    try testing.expectEqual(@as(i64, 7), util.getInt(proj, "configurationGeneration").?);
    try testing.expectEqual(@as(i64, 3), util.getInt(proj, "routingRulesCount").?);
    const rules = util.get(proj, "rules").?;
    try testing.expectEqual(@as(usize, 3), rules.array.items.len);
    var managed_index: ?usize = null;
    for (rules.array.items, 0..) |rule, idx| {
        if (util.getBool(rule, "isManaged").?) managed_index = idx;
    }
    try testing.expectEqual(@as(?usize, 1), managed_index);
    try testing.expect(util.get(rules.array.items[1], "managedId") != null);
    try testing.expectEqual(@as(usize, 1), util.get(util.get(proj, "managedRouteIntent").?, "managedRules").?.array.items.len);
    try testing.expect(isDigestHex(util.getStr(proj, "wholeConfigSha256").?));
    try testing.expectEqualStrings(
        util.getStr(proj, "wholeConfigSha256").?,
        util.getStr(proj, "wholeConfigSafeDigest").?,
    );
    const blob = try util.canonicalAlloc(a, proj);
    // Rule selectors are digested only: no secret, credential, uuid or proxy
    // material ever reaches the projection. (The root-authoritative managed
    // intent carries its allowlisted selector VALUE by contract, so only the
    // rule body is checked for selectors here.)
    for ([_][]const u8{ "a92f8c9f", "privateKey", "shortId", "6KzhM9OB", "abcdef0123456789", "user.example.com" }) |secret| {
        try testing.expect(std.mem.indexOf(u8, blob, secret) == null);
    }
}

test "observation document keeps the v1 schema fields and probe sentinels" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    _ = util.setScratch(a);
    defer _ = util.setScratch(null);
    var tmp = try util.TestTmp.init("observation");
    defer tmp.deinit();
    const root = try std.fmt.allocPrint(a, "{s}/root", .{tmp.path});
    var paths = Paths{
        .root = root,
        .rill_config = try std.fmt.allocPrint(a, "{s}/rill.json", .{tmp.path}),
        .out = try std.fmt.allocPrint(a, "{s}/status.json", .{tmp.path}),
        .route_topology = try std.fmt.allocPrint(a, "{s}/topology.json", .{tmp.path}),
        .generation_file = try std.fmt.allocPrint(a, "{s}/generation", .{tmp.path}),
        .history = try std.fmt.allocPrint(a, "{s}/history", .{tmp.path}),
        .observer_lock = try std.fmt.allocPrint(a, "{s}/.lock", .{tmp.path}),
        .xray_bin = "/nonexistent/xray",
        .nginx_bin = "/nonexistent/nginx",
        .systemctl_bin = "/bin/false",
    };
    const body = "{\"inbounds\":[]}\n";
    try fs.writeAtomic(try paths.xrayConfig(a), body, 0o640);

    const data = try buildObservation(a, paths);
    try testing.expectEqual(@as(i64, 1), util.getInt(data, "schemaVersion").?);
    try testing.expect(util.getInt(data, "capturedAtEpochSeconds").? > 1_600_000_000);
    const xray = util.get(data, "xrayConfig").?;
    try testing.expectEqual(true, util.getBool(xray, "present").?);
    try testing.expectEqual(true, util.getBool(xray, "safe").?);
    try testing.expectEqualStrings(&util.sha256Hex(body), util.getStr(xray, "sha256").?);
    try testing.expectEqual(@as(i64, body.len), util.getInt(xray, "size").?);
    try testing.expectEqual(false, util.getBool(util.get(data, "nginxConfig").?, "present").?);
    try testing.expectEqual(false, util.getBool(util.get(data, "installConfig").?, "present").?);

    // no binary installed -> the `missing` sentinel, never a probe
    for ([_][]const u8{ "xrayValidation", "nginxValidation" }) |key| {
        const block = util.get(data, key).?;
        try testing.expectEqual(false, util.getBool(block, "ok").?);
        try testing.expectEqual(@as(i64, 66), util.getInt(block, "returnCode").?);
        try testing.expectEqualStrings(&util.sha256Hex("missing"), util.getStr(block, "outputSha256").?);
    }
    // installed tool that exits 1 with no output
    const services = util.get(data, "services").?;
    const xray_svc = util.get(services, "xray").?;
    try testing.expectEqual(false, util.getBool(xray_svc, "ok").?);
    try testing.expectEqual(@as(i64, 1), util.getInt(xray_svc, "returnCode").?);
    try testing.expectEqualStrings(&util.sha256Hex(""), util.getStr(xray_svc, "outputSha256").?);
}

test "observer lock is exclusive, bounded and rejects a symlink" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    _ = util.setScratch(a);
    defer _ = util.setScratch(null);
    var tmp = try util.TestTmp.init("observer-lock");
    defer tmp.deinit();
    const path = try std.fmt.allocPrint(a, "{s}/sub/.observer.lock", .{tmp.path});

    var held = try ObserverLock.acquire(path, 100);
    // flock is per open file description: a second acquire must not succeed.
    try testing.expectError(Error.ObserverLockTimeout, ObserverLock.acquire(path, 60));
    held.release();
    var again = try ObserverLock.acquire(path, 100);
    again.release();

    // a pre-existing symlink at the lock path fails closed (never followed)
    const target = try std.fmt.allocPrint(a, "{s}/elsewhere.lock", .{tmp.path});
    try fs.writeAtomic(target, "", 0o600);
    const link = try std.fmt.allocPrint(a, "{s}/linked.lock", .{tmp.path});
    try symlinkTo(a, target, link);
    try testing.expectError(fs.FsError.SymLinkLoop, ObserverLock.acquire(link, 10));
}

test "observe transaction is idempotent across runs and writes both documents" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    _ = util.setScratch(a);
    defer _ = util.setScratch(null);
    var tmp = try util.TestTmp.init("observe-transaction");
    defer tmp.deinit();
    const root = try std.fmt.allocPrint(a, "{s}/root", .{tmp.path});
    var paths = Paths{
        .root = root,
        .rill_config = try std.fmt.allocPrint(a, "{s}/rill.json", .{tmp.path}),
        .out = try std.fmt.allocPrint(a, "{s}/status/xray-observation.json", .{tmp.path}),
        .route_topology = try std.fmt.allocPrint(a, "{s}/status/route-topology.json", .{tmp.path}),
        .generation_file = try std.fmt.allocPrint(a, "{s}/generation", .{tmp.path}),
        .history = try std.fmt.allocPrint(a, "{s}/history", .{tmp.path}),
        .observer_lock = try std.fmt.allocPrint(a, "{s}/status/.observer.lock", .{tmp.path}),
        .xray_bin = "/bin/true",
        .nginx_bin = "/bin/true",
        .systemctl_bin = "/bin/true",
    };
    const config_body = "{\"routing\":{\"rules\":[{\"type\":\"field\",\"domain\":[\"a.example\"],\"outboundTag\":\"direct\"}]}}\n";
    try fs.writeAtomic(try paths.xrayConfig(a), config_body, 0o640);
    try fs.writeAtomic(try std.fmt.allocPrint(a, "{s}/b.conf", .{try paths.nginxConfig(a)}), "server {}", 0o640);
    try fs.writeAtomic(try paths.installConfig(a), "{\"installed\":true}\n", 0o640);
    try fs.writeAtomic(paths.generation_file, "3\n", 0o640);

    _ = try observeTransaction(a, paths);
    const observation = try readJsonValue(a, paths.out);
    try testing.expectEqual(@as(i64, 1), util.getInt(observation, "schemaVersion").?);
    try testing.expectEqual(true, util.getBool(util.get(observation, "xrayConfig").?, "safe").?);
    try testing.expectEqual(@as(i64, 1), util.getInt(util.get(observation, "nginxConfig").?, "files").?);
    const topology_doc = try readJsonValue(a, paths.route_topology);
    try testing.expectEqual(@as(i64, 3), util.getInt(topology_doc, "configurationGeneration").?);
    try testing.expectEqual(@as(i64, 1), util.getInt(topology_doc, "routingRulesCount").?);

    var journal = EventJournal.init(a, paths.history, SEGMENT_BYTES, TOTAL_BYTES);
    const first_events = try journal.read(null);
    try testing.expectEqual(@as(usize, 1), first_events.len);
    try testing.expectEqualStrings("baseline_observed", util.getStr(first_events[0], "eventType").?);
    try testing.expect(!try fs.existsStrict(try paths.checkpoint(a)));

    // Second run: the semantic state did not change -> no duplicate event.
    _ = try observeTransaction(a, paths);
    const second_events = try journal.read(null);
    try testing.expectEqual(@as(usize, 1), second_events.len);
    try testing.expectEqualStrings("baseline_observed", util.getStr(second_events[0], "eventType").?);
    var meta = EventJournal.init(a, paths.history, SEGMENT_BYTES, TOTAL_BYTES);
    const state = try meta.recover();
    try testing.expectEqual(@as(i64, 2), state.next_sequence);

    // A real config change produces exactly one config event.
    try fs.writeAtomic(try paths.xrayConfig(a), "{\"routing\":{\"rules\":[]}}\n", 0o640);
    _ = try observeTransaction(a, paths);
    const third_events = try journal.read(null);
    try testing.expectEqual(@as(usize, 2), third_events.len);
    try testing.expectEqual(@as(usize, 1), countEvents(third_events, "xray_config_changed"));
}

