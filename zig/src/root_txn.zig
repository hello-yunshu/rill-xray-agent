//! Root-apply host transaction (FZ-03).
//!
//! This is a separate security domain from the runtime operation WAL.  It
//! owns the root-only generation, a hashed per-decision work directory, the
//! managed-config backup, durable commit/rollback bundles and the delivery
//! artifacts consumed by Runtime reconciliation.
//!
//! Persistence order follows python/rill_xray_agent/root_txn.py:
//!   request/meta -> prepared -> applying -> applied -> verified ->
//!   commit-intent -> hooks -> commit bundle -> result -> receipt ->
//!   delivery -> terminal state.
//! A failure before the commit bundle starts an ordered rollback.  Once the
//! bundle is durable, recovery materializes that outcome instead of guessing
//! from the last transient state.
//!
//! The caller supplies the actual managed-file mutation, candidate verifier,
//! post-restart verifier and real host restart callback.  This module never
//! executes a shell command and never derives a path from an unvalidated id.

const std = @import("std");
const builtin = @import("builtin");
const util = @import("util.zig");
const fs = @import("fsutil.zig");
const build_options = @import("build_options");

pub const Allocator = std.mem.Allocator;
const linux = std.os.linux;

pub const DEFAULT_GENERATION_PATH = "/var/lib/rill-xray-agent-root/generation";
pub const RILL_GROUP = "rill-xray-agent";
pub const MAX_JSON_BYTES: usize = 4 * 1024 * 1024;
pub const MAX_BACKUP_BYTES: usize = 256 * 1024 * 1024;
pub const WORKDIR_MODE: u32 = 0o750;
pub const ARTIFACT_MODE: u32 = 0o640;
pub const PRIVATE_MODE: u32 = 0o600;
pub const MANAGED_MODE: u32 = 0o640;

pub const Error = error{
    InvalidDecisionId,
    InvalidRequest,
    GenerationMismatch,
    GenerationInvalid,
    UnsafePath,
    InvalidMetadata,
    BackupMissing,
    BackupDigestMismatch,
    CommitDigestMismatch,
    InvalidBundle,
    VerifyFailed,
    PreVerifyFailed,
    RestartFailed,
    RestartRequired,
    HookFailed,
    CallbacksRequired,
    RestoreFailed,
    RollbackUnverified,
    FaultInjected,
    LockBusy,
    Io,
    OutOfMemory,
};

/// Explicit process boundary.  Production wiring must provide the real
/// systemd restart+active check; `null` preserves file-only/test operation
/// exactly like the Python reference.  Returning false means live convergence
/// failed and the transaction must roll back / remain unverified.
pub const RestartFn = *const fn (ctx: ?*anyopaque) bool;
pub const MutationFn = *const fn (ctx: ?*anyopaque) anyerror!void;
pub const VerifyFn = *const fn (ctx: ?*anyopaque) bool;
pub const CandidateVerifyFn = *const fn (ctx: ?*anyopaque, candidate_path: []const u8) bool;
pub const HookFn = *const fn (ctx: ?*anyopaque) anyerror!void;

pub const Callbacks = struct {
    apply: ?MutationFn = null,
    apply_ctx: ?*anyopaque = null,
    verify: ?VerifyFn = null,
    verify_ctx: ?*anyopaque = null,
    restart: ?RestartFn = null,
    restart_ctx: ?*anyopaque = null,
    pre_verify: ?CandidateVerifyFn = null,
    pre_verify_ctx: ?*anyopaque = null,
    commit_hook: ?HookFn = null,
    commit_hook_ctx: ?*anyopaque = null,
    rollback_hook: ?HookFn = null,
    rollback_hook_ctx: ?*anyopaque = null,
};

pub const Config = struct {
    /// Root transaction directory (not the unprivileged state root).
    root: []const u8,
    /// Runtime delivery directory; route-delivery.json is written beneath it.
    delivery: []const u8,
    generation_file: []const u8 = DEFAULT_GENERATION_PATH,
    /// Optional cross-check for legacy metadata.  Main apply should set this
    /// to its fixed, already validated managed-config path.
    expected_managed_path: ?[]const u8 = null,
};

pub const Outcome = struct {
    status: []const u8,
    result: util.Value,
    receipt: util.Value,
    /// The parsed values are owned by the caller's arena/allocator.  This
    /// optional parsed token lets a caller release them when desired.
    parsed: ?util.Parsed = null,

    pub fn deinit(self: *Outcome) void {
        if (self.parsed) |*parsed| parsed.deinit();
        self.parsed = null;
    }
};

pub const ScanReport = struct {
    work_dir: []u8,
    state: ?[]u8,
    commit_bundle: bool,
    result: bool,
    receipt: bool,
    safe: bool,
    unsafe: bool,
    recovery_required: bool,
};

pub const Scan = struct {
    entries: []ScanReport,

    pub fn deinit(self: *Scan, alloc: Allocator) void {
        if (self.entries.len == 0) return;
        for (self.entries) |entry| {
            alloc.free(entry.work_dir);
            if (entry.state) |s| alloc.free(s);
        }
        alloc.free(self.entries);
    }

    /// JSON projection compatible with scan_recovery_state() reports.
    pub fn value(self: Scan, alloc: Allocator) !util.Value {
        var arr = std.json.Array.init(alloc);
        for (self.entries) |entry| {
            var o = util.objAlloc(alloc);
            o.object.put(alloc, "workDir", .{ .string = entry.work_dir }) catch return Error.OutOfMemory;
            if (entry.state) |s| {
                o.object.put(alloc, "state", .{ .string = s }) catch return Error.OutOfMemory;
            } else {
                o.object.put(alloc, "state", .null) catch return Error.OutOfMemory;
            }
            o.object.put(alloc, "commitBundle", .{ .bool = entry.commit_bundle }) catch return Error.OutOfMemory;
            o.object.put(alloc, "result", .{ .bool = entry.result }) catch return Error.OutOfMemory;
            o.object.put(alloc, "receipt", .{ .bool = entry.receipt }) catch return Error.OutOfMemory;
            o.object.put(alloc, "safe", .{ .bool = entry.safe }) catch return Error.OutOfMemory;
            o.object.put(alloc, "unsafe", .{ .bool = entry.unsafe }) catch return Error.OutOfMemory;
            o.object.put(alloc, "recoveryRequired", .{ .bool = entry.recovery_required }) catch return Error.OutOfMemory;
            arr.append(o) catch return Error.OutOfMemory;
        }
        return .{ .array = arr };
    }
};

fn isTerminal(s: []const u8) bool {
    return util.eql(s, "committed") or util.eql(s, "rolledBack") or
        util.eql(s, "rollbackUnverified");
}

fn isRecoverable(s: []const u8) bool {
    const values = [_][]const u8{
        "prepared",        "applying", "applied", "verified", "commit-intent",
        "rollback-intent",
    };
    for (values) |v| if (util.eql(s, v)) return true;
    return false;
}

fn validId(did: []const u8) bool {
    if (did.len == 0 or did.len > 128) return false;
    for (did) |c| {
        if (!(std.ascii.isAlphanumeric(c) or c == '_' or c == '-')) return false;
    }
    return true;
}

pub fn validatedId(did: []const u8) Error![]const u8 {
    if (!validId(did)) return Error.InvalidDecisionId;
    return did;
}

/// workDirName(did) is sha256(canonical JSON string), matching Python digest.
/// Hash the escaped string incrementally so this cannot fall back to a
/// different (unsafe) name on allocation failure.
pub fn workDirName(did: []const u8) [64]u8 {
    var h = std.crypto.hash.sha2.Sha256.init(.{});
    h.update("\"");
    const hex = "0123456789abcdef";
    for (did) |c| {
        switch (c) {
            '"' => h.update("\\\""),
            '\\' => h.update("\\\\"),
            '\n' => h.update("\\n"),
            '\r' => h.update("\\r"),
            '\t' => h.update("\\t"),
            0x08 => h.update("\\b"),
            0x0c => h.update("\\f"),
            0x00...0x07, 0x0b, 0x0e...0x1f => {
                h.update("\\u00");
                const escape = [2]u8{ hex[(c >> 4) & 0xf], hex[c & 0xf] };
                h.update(&escape);
            },
            else => h.update(&[_]u8{c}),
        }
    }
    h.update("\"");
    var raw: [32]u8 = undefined;
    h.final(&raw);
    return std.fmt.bytesToHex(raw, .lower);
}

fn joinAlloc(alloc: Allocator, a: []const u8, b: []const u8) ![]u8 {
    return std.fmt.allocPrint(alloc, "{s}/{s}", .{ a, b });
}

fn join3(alloc: Allocator, a: []const u8, b: []const u8, c: []const u8) ![]u8 {
    return std.fmt.allocPrint(alloc, "{s}/{s}/{s}", .{ a, b, c });
}

fn intField(v: util.Value, key: []const u8) ?i64 {
    return util.getInt(v, key);
}

fn stringField(v: util.Value, key: []const u8) ?[]const u8 {
    return util.getStr(v, key);
}

fn cloneValue(alloc: Allocator, v: util.Value) !util.Value {
    return util.clone(alloc, v);
}

/// Best-effort runtime DAC projection, matching the Python helper.  chown is
/// only attempted by root and group lookup failure is intentionally non-fatal;
/// the explicit chmod is never silently ignored for transaction artifacts.
fn ensureRuntimeReadableFd(fd: linux.fd_t, mode: u32) Error!void {
    switch (linux.errno(linux.fchmod(fd, mode))) {
        .SUCCESS => {},
        else => return Error.Io,
    }
    if (linux.geteuid() == 0) {
        if (runtimeGid()) |gid| _ = linux.fchown(fd, 0, gid);
    }
    // Persist the mode/owner changes as well as the bytes/rename performed by
    // fsutil.writeAtomic.  fsync failures must never be swallowed.
    switch (linux.errno(linux.fsync(fd))) {
        .SUCCESS => return,
        else => return Error.Io,
    }
}

fn ensureRuntimeReadable(path: []const u8, mode: u32) Error!void {
    const z = pathZ(path) catch return Error.Io;
    const rc = linux.openat(linux.AT.FDCWD, z, .{
        .ACCMODE = .RDONLY,
        .NOFOLLOW = true,
        .CLOEXEC = true,
    }, 0);
    const fd: i32 = switch (linux.errno(rc)) {
        .SUCCESS => @intCast(rc),
        else => return Error.Io,
    };
    defer _ = linux.close(fd);
    try ensureRuntimeReadableFd(fd, mode);
}

/// Resolve the local group through /etc/group without libc/NSS.  This is
/// best-effort exactly like Python's getgrnam failure handling.  The file is
/// only accepted when root-owned and non-symlinked.
fn runtimeGid() ?u32 {
    const st = fs.statNoFollow("/etc/group") catch return null;
    if (!linux.S.ISREG(st.mode) or st.uid != 0 or st.size > 4 * 1024 * 1024) return null;
    const data = fs.readFileAlloc(std.heap.page_allocator, "/etc/group", 4 * 1024 * 1024) catch return null;
    defer std.heap.page_allocator.free(data);
    var lines = std.mem.splitScalar(u8, data, '\n');
    while (lines.next()) |line| {
        var fields = std.mem.splitScalar(u8, line, ':');
        const name = fields.next() orelse continue;
        if (!util.eql(name, RILL_GROUP)) continue;
        _ = fields.next(); // password
        const gid_text = fields.next() orelse return null;
        return std.fmt.parseInt(u32, gid_text, 10) catch null;
    }
    return null;
}

const max_path = 4096;
fn pathZ(path: []const u8) error{Io}![*:0]const u8 {
    if (path.len >= max_path) return error.Io;
    var buf: [max_path]u8 = undefined;
    @memcpy(buf[0..path.len], path);
    buf[path.len] = 0;
    const stable = struct {
        threadlocal var value: [max_path]u8 = undefined;
    };
    stable.value = buf;
    return @ptrCast(&stable.value);
}

fn assertDirectoryIfExists(path: []const u8) Error!void {
    try assertSafeParent(path);
    const st = fs.statTry(path) catch return Error.UnsafePath;
    if (st) |info| {
        if (!linux.S.ISDIR(info.mode) or linux.S.ISLNK(info.mode)) return Error.UnsafePath;
    }
}

/// Write `route-delivery.json` beneath the delivery directory using directory
/// file descriptors opened O_NOFOLLOW. The state tree is owned by the
/// unprivileged Runtime, so a pathname check followed by a pathname write is a
/// TOCTOU: swapping `delivery` for a symlink between the two could redirect a
/// root write into a root-only directory. Every lookup and rename below is
/// relative to the already-opened descriptor; a swap can only make the open
/// fail closed, never redirect the write.
fn writeDeliveryAtomic(self: *Transaction, v: util.Value) Error!void {
    const delivery_path = self.cfg.delivery;
    if (delivery_path.len == 0 or delivery_path[0] != '/') return Error.UnsafePath;
    try assertSafeParent(delivery_path);
    const parent_path = std.fs.path.dirname(delivery_path) orelse return Error.UnsafePath;
    const base = std.fs.path.basename(delivery_path);
    if (base.len == 0 or util.eql(base, ".") or util.eql(base, "..")) return Error.UnsafePath;
    fs.mkdirp(parent_path) catch return Error.Io;
    const parent = fs.openDirNoFollow(parent_path) catch return Error.UnsafePath;
    defer parent.close();

    var base_buf: [max_path]u8 = undefined;
    if (base.len + 1 > base_buf.len) return Error.UnsafePath;
    @memcpy(base_buf[0..base.len], base);
    base_buf[base.len] = 0;
    const base_z: [*:0]const u8 = @ptrCast(&base_buf);
    const mk = linux.mkdirat(parent.fd, base_z, 0o750);
    switch (linux.errno(mk)) {
        .SUCCESS, .EXIST => {},
        else => return Error.Io,
    }
    const dir_rc = linux.openat(parent.fd, base_z, .{
        .ACCMODE = .RDONLY,
        .DIRECTORY = true,
        .NOFOLLOW = true,
        .CLOEXEC = true,
    }, 0);
    const dir_fd: linux.fd_t = switch (linux.errno(dir_rc)) {
        .SUCCESS => @intCast(dir_rc),
        else => return Error.UnsafePath,
    };
    defer _ = linux.close(dir_fd);
    // The Runtime only reads delivery. Tighten the directory to root-owned
    // group-readable on every write so the service user cannot replace it.
    _ = linux.fchmod(dir_fd, 0o750);
    if (linux.geteuid() == 0) {
        if (runtimeGid()) |gid| _ = linux.fchown(dir_fd, 0, gid);
    }

    const scratch = util.scratch();
    const body = util.canonicalAlloc(scratch, v) catch return Error.OutOfMemory;
    defer scratch.free(body);
    const data = std.fmt.allocPrint(scratch, "{s}\n", .{body}) catch return Error.OutOfMemory;
    defer scratch.free(data);

    var rand: [12]u8 = undefined;
    util.randomBytes(&rand);
    const token = std.fmt.bytesToHex(rand, .lower);
    const tmp_name = std.fmt.allocPrint(self.alloc, ".route-delivery.json.tmp.{s}", .{token}) catch return Error.OutOfMemory;
    defer self.alloc.free(tmp_name);
    if (tmp_name.len + 1 > base_buf.len) return Error.UnsafePath;
    var tmp_buf: [max_path]u8 = undefined;
    @memcpy(tmp_buf[0..tmp_name.len], tmp_name);
    tmp_buf[tmp_name.len] = 0;
    const tmp_z: [*:0]const u8 = @ptrCast(&tmp_buf);

    const open_rc = linux.openat(dir_fd, tmp_z, .{
        .ACCMODE = .WRONLY,
        .CREAT = true,
        .EXCL = true,
        .NOFOLLOW = true,
        .CLOEXEC = true,
    }, ARTIFACT_MODE);
    const fd: linux.fd_t = switch (linux.errno(open_rc)) {
        .SUCCESS => @intCast(open_rc),
        else => return Error.Io,
    };
    var closed = false;
    errdefer if (!closed) {
        _ = linux.close(fd);
        _ = linux.unlinkat(dir_fd, tmp_z, 0);
    };
    var file = fs.Fd{ .fd = fd };
    file.writeAll(data) catch return Error.Io;
    try ensureRuntimeReadableFd(fd, ARTIFACT_MODE);
    file.close();
    closed = true;

    var final_buf: [max_path]u8 = undefined;
    const final_name = "route-delivery.json";
    @memcpy(final_buf[0..final_name.len], final_name);
    final_buf[final_name.len] = 0;
    const final_z: [*:0]const u8 = @ptrCast(&final_buf);
    switch (linux.errno(linux.renameat(dir_fd, tmp_z, dir_fd, final_z))) {
        .SUCCESS => {},
        else => {
            _ = linux.unlinkat(dir_fd, tmp_z, 0);
            return Error.Io;
        },
    }
    switch (linux.errno(linux.fsync(dir_fd))) {
        .SUCCESS => {},
        else => return Error.Io,
    }
}

fn mkdirMode(path: []const u8, mode: u32) Error!void {
    // fsutil.mkdirp creates missing parents 0755.  Transaction leaf modes are
    // then explicitly corrected; existing directories are never chowned or
    // relaxed recursively.
    try assertSafeParent(path);
    fs.mkdirp(path) catch return Error.Io;
    try ensureRuntimeReadable(path, mode);
}

/// Reject symlinked ancestor directories.  A symlink directly below `/` is
/// allowed as a trusted OS root alias (for example macOS `/var -> private/var`
/// or `/tmp -> private/tmp`), matching safe_fs._trusted_root_alias.  Missing
/// components end the walk: no deeper existing component can redirect us.
fn assertSafeParent(path: []const u8) Error!void {
    if (path.len == 0) return Error.UnsafePath;
    for (path) |c| if (c == 0) return Error.UnsafePath;
    var component = std.mem.splitScalar(u8, path, '/');
    while (component.next()) |part| {
        if (util.eql(part, "..")) return Error.UnsafePath;
    }
    const parent = std.fs.path.dirname(path) orelse ".";
    if (util.eql(parent, ".") or util.eql(parent, "/")) return;
    var i: usize = 1;
    while (i <= parent.len) : (i += 1) {
        if (i != parent.len and parent[i] != '/') continue;
        const prefix = parent[0..i];
        if (prefix.len <= 1) continue;
        const st = fs.statNoFollow(prefix) catch |err| switch (err) {
            fs.FsError.FileNotFound => return,
            else => return Error.UnsafePath,
        };
        if (linux.S.ISLNK(st.mode)) {
            // Only a one-component root alias is exempt.
            if (prefix[0] != '/' or std.mem.indexOfScalar(u8, prefix[1..], '/') != null)
                return Error.UnsafePath;
            continue;
        }
        if (!linux.S.ISDIR(st.mode)) return Error.UnsafePath;
    }
}

fn writeJsonAtomic(path: []const u8, v: util.Value, mode: u32) Error!void {
    try assertSafeParent(path);
    const scratch = util.scratch();
    const body = util.canonicalAlloc(scratch, v) catch return Error.OutOfMemory;
    defer scratch.free(body);
    const bytes = std.fmt.allocPrint(scratch, "{s}\n", .{body}) catch return Error.OutOfMemory;
    defer scratch.free(bytes);
    fs.writeAtomic(path, bytes, mode) catch return Error.Io;
    ensureRuntimeReadable(path, mode) catch return Error.Io;
}

fn writeBytesAtomic(path: []const u8, bytes: []const u8, mode: u32) Error!void {
    try assertSafeParent(path);
    fs.writeAtomic(path, bytes, mode) catch return Error.Io;
    ensureRuntimeReadable(path, mode) catch return Error.Io;
}

fn readJsonOwned(alloc: Allocator, path: []const u8) !util.Parsed {
    try assertSafeParent(path);
    const st = try fs.statTry(path);
    if (st == null or !linux.S.ISREG(st.?.mode) or linux.S.ISLNK(st.?.mode)) return error.InvalidJson;
    return fs.readJson(alloc, path);
}

fn readSmallOwned(alloc: Allocator, path: []const u8, max: usize) Error![]u8 {
    const st = (fs.statTry(path) catch return Error.Io) orelse return Error.Io;
    if (!linux.S.ISREG(st.mode) or linux.S.ISLNK(st.mode) or st.size > max) return Error.Io;
    return fs.readFileAlloc(alloc, path, max) catch return Error.Io;
}

var test_fault_point: ?[]const u8 = null;
var test_now: ?i64 = null;

/// Test-runner-only deterministic fault selector.  Release executables can
/// only use the explicit compiled option + RILL_ENABLE_TEST_FAULTS path.
pub fn setTestFaultForTest(point: ?[]const u8) void {
    if (builtin.is_test) test_fault_point = point;
}

pub fn setTestNowForTest(seconds: ?i64) void {
    if (builtin.is_test) test_now = seconds;
}

fn nowSeconds() i64 {
    if (builtin.is_test) {
        if (test_now) |now| return now;
    }
    return util.nowSeconds();
}

fn isEnabledPoint(point: []const u8) bool {
    if (!build_options.root_txn_fault_injection) return false;
    if (builtin.is_test) {
        if (test_fault_point) |selected| return util.eql(selected, point);
    }
    if (util.getenv("RILL_ENABLE_TEST_FAULTS")) |v| {
        if (!util.eql(v, "1")) return false;
    } else return false;
    const name = std.fmt.allocPrint(std.heap.page_allocator, "RILL_FAULT_{s}", .{point}) catch return false;
    defer std.heap.page_allocator.free(name);
    return util.eql(util.getenv(name) orelse "", "1");
}

fn fault(point: []const u8) Error!void {
    if (isEnabledPoint(point)) return Error.FaultInjected;
}

fn failAfterCommitBundle() bool {
    if (!build_options.root_txn_fault_injection) return false;
    if (builtin.is_test and test_fault_point != null and
        util.eql(test_fault_point.?, "AFTER_COMMIT_BUNDLE")) return true;
    if (!util.eql(util.getenv("RILL_ENABLE_TEST_FAULTS") orelse "", "1")) return false;
    return util.eql(util.getenv("RILL_FAIL_AFTER_COMMIT_BUNDLE") orelse "", "1");
}

pub const Transaction = struct {
    alloc: Allocator,
    cfg: Config,
    lock: ?fs.FileLock = null,
    /// Restart callback used only by privileged recoverAll().  It is separate
    /// from an apply call because recovery has no caller callback struct.
    recovery_restart: ?RestartFn = null,
    recovery_restart_ctx: ?*anyopaque = null,

    pub fn init(alloc: Allocator, cfg: Config) Transaction {
        return .{ .alloc = alloc, .cfg = cfg };
    }

    pub fn deinit(self: *Transaction) void {
        if (self.lock) |*lock| lock.release();
        self.lock = null;
    }

    pub fn acquire(self: *Transaction) Error!void {
        try assertDirectoryIfExists(self.cfg.root);
        const path = try joinAlloc(self.alloc, self.cfg.root, ".single-flight.lock");
        const lock = fs.FileLock.acquire(path) catch return Error.LockBusy;
        self.lock = lock;
    }

    pub fn generation(self: *Transaction) Error!i64 {
        try assertSafeParent(self.cfg.generation_file);
        const bytes = fs.readFileAlloc(self.alloc, self.cfg.generation_file, 4096) catch |err| switch (err) {
            fs.FsError.FileNotFound => return 0,
            else => return Error.Io,
        };
        defer self.alloc.free(bytes);
        const text = std.mem.trim(u8, bytes, " \t\r\n");
        if (text.len == 0) return Error.GenerationInvalid;
        return std.fmt.parseInt(i64, text, 10) catch Error.GenerationInvalid;
    }

    pub fn writeGeneration(self: *Transaction, value: i64) Error!void {
        if (value < 0) return Error.GenerationInvalid;
        const bytes = std.fmt.allocPrint(self.alloc, "{d}\n", .{value}) catch return Error.OutOfMemory;
        defer self.alloc.free(bytes);
        // The generation is group-readable by the unprivileged Runtime.
        try writeBytesAtomic(self.cfg.generation_file, bytes, ARTIFACT_MODE);
    }

    /// Return a newly allocated, hash-named work directory.  The id is
    /// validated before this path is constructed.
    pub fn workDir(self: *Transaction, did: []const u8) Error![]u8 {
        const id = try validatedId(did);
        const hash = workDirName(id);
        return joinAlloc(self.alloc, self.cfg.root, &hash) catch Error.OutOfMemory;
    }

    fn artifactPath(self: *Transaction, w: []const u8, name: []const u8) Error![]u8 {
        return joinAlloc(self.alloc, w, name) catch Error.OutOfMemory;
    }

    pub fn state(self: *Transaction, w: []const u8, s: []const u8, extra: ?util.Value) Error!void {
        var o = util.objAlloc(self.alloc);
        try self.put(&o, "schemaVersion", 1);
        try self.put(&o, "state", s);
        if (extra) |x| {
            if (x == .object) {
                var it = x.object.iterator();
                while (it.next()) |e| try util.put(&o, e.key_ptr.*, e.value_ptr.*);
            }
        }
        const p = try self.artifactPath(w, "state.json");
        defer self.alloc.free(p);
        try writeJsonAtomic(p, o, ARTIFACT_MODE);
    }

    fn readStateName(self: *Transaction, w: []const u8) Error!?[]u8 {
        const p = try self.artifactPath(w, "state.json");
        defer self.alloc.free(p);
        var parsed = readJsonOwned(self.alloc, p) catch return null;
        defer parsed.deinit();
        const name = stringField(parsed.value, "state") orelse return null;
        return self.alloc.dupe(u8, name) catch Error.OutOfMemory;
    }

    fn readRequest(self: *Transaction, w: []const u8) Error!util.Parsed {
        const p = try self.artifactPath(w, "request.json");
        defer self.alloc.free(p);
        return readJsonOwned(self.alloc, p) catch Error.InvalidRequest;
    }

    fn readMetadata(self: *Transaction, w: []const u8) Error!util.Parsed {
        const p = try self.artifactPath(w, "backup-metadata.json");
        defer self.alloc.free(p);
        return readJsonOwned(self.alloc, p) catch Error.InvalidMetadata;
    }

    fn backupPath(self: *Transaction, w: []const u8) Error![]u8 {
        return self.artifactPath(w, "managed.backup");
    }

    fn requestDid(self: *Transaction, w: []const u8) Error![]u8 {
        var parsed = try self.readRequest(w);
        defer parsed.deinit();
        const did = stringField(parsed.value, "recommendationId") orelse return Error.InvalidRequest;
        const owned = self.alloc.dupe(u8, did) catch return Error.OutOfMemory;
        errdefer self.alloc.free(owned);
        _ = try validatedId(owned);
        return owned;
    }

    fn buildBundle(
        self: *Transaction,
        did: []const u8,
        request: util.Value,
        old: i64,
        terminal: []const u8,
        outcome: []const u8,
    ) Error!util.Value {
        const auto_id = try autoOutcomeIdFor(self.alloc, request);
        const next = old + if (util.eql(terminal, "committed")) @as(i64, 1) else @as(i64, 0);
        const now = nowSeconds();

        var body = util.objAlloc(self.alloc);
        try self.put(&body, "schemaVersion", 2);
        try self.put(&body, "decisionId", did);
        try self.put(&body, "outcome", outcome);
        try self.put(&body, "observedAtEpochSeconds", now);
        try self.put(&body, "configurationGeneration", old);
        try self.put(&body, "nextConfigurationGeneration", next);
        if (auto_id) |id| try self.put(&body, "autoOutcomeId", id) else try self.put(&body, "autoOutcomeId", .null);
        if (util.get(request, "applyType")) |apply_type| try self.put(&body, "applyType", apply_type) else try self.put(&body, "applyType", .null);

        const result_sha = util.digestHex(self.alloc, body) catch return Error.OutOfMemory;
        var result = try cloneValue(self.alloc, body);
        try self.put(&result, "resultSha256", &result_sha);

        const tx_digest = blk: {
            var pair = util.objAlloc(self.alloc);
            try self.put(&pair, "request", request);
            try self.put(&pair, "result", result);
            break :blk util.digestHex(self.alloc, pair) catch return Error.OutOfMemory;
        };
        var receipt = util.objAlloc(self.alloc);
        try self.put(&receipt, "schemaVersion", 1);
        try self.put(&receipt, "decisionId", did);
        try self.put(&receipt, "resultSha256", &result_sha);
        try self.put(&receipt, "transactionSha256", &tx_digest);
        try self.put(&receipt, "createdAtEpochSeconds", now);
        if (auto_id) |id| try self.put(&receipt, "autoOutcomeId", id) else try self.put(&receipt, "autoOutcomeId", .null);
        if (util.get(request, "applyType")) |apply_type| try self.put(&receipt, "applyType", apply_type) else try self.put(&receipt, "applyType", .null);

        var delivery = util.objAlloc(self.alloc);
        try self.put(&delivery, "schemaVersion", 1);
        try self.put(&delivery, "request", request);
        try self.put(&delivery, "result", result);
        try self.put(&delivery, "receipt", receipt);

        var base = util.objAlloc(self.alloc);
        try self.put(&base, "schemaVersion", 1);
        try self.put(&base, "terminalState", terminal);
        try self.put(&base, "nextConfigurationGeneration", next);
        try self.put(&base, "result", result);
        try self.put(&base, "receipt", receipt);
        try self.put(&base, "delivery", delivery);
        const commit_sha = util.digestHex(self.alloc, base) catch return Error.OutOfMemory;
        try self.put(&base, "commitSha256", &commit_sha);
        return base;
    }

    fn put(self: *Transaction, obj: *util.Value, key: []const u8, value: anytype) Error!void {
        const T = @TypeOf(value);
        var v: util.Value = undefined;
        var copied_string: ?[]u8 = null;
        if (T == util.Value) {
            v = value;
        } else if (@typeInfo(T) == .enum_literal) {
            v = value;
        } else if (T == ?[64]u8) {
            if (value) |text_value| {
                const copy = self.alloc.dupe(u8, &text_value) catch return Error.OutOfMemory;
                copied_string = copy;
                v = .{ .string = copy };
            } else {
                v = .null;
            }
        } else if (T == []const u8 or T == *const [64]u8 or T == [64]u8) {
            // Digest arrays and optional-id captures often live on this
            // frame.  JSON object values do not copy their string payload, so
            // persist every inserted string in the caller's allocator.
            const text: []const u8 = if (T == [64]u8) &value else value;
            const copy = self.alloc.dupe(u8, text) catch return Error.OutOfMemory;
            copied_string = copy;
            v = .{ .string = copy };
        } else if (T == bool) {
            v = .{ .bool = value };
        } else if (@typeInfo(T) == .int or @typeInfo(T) == .comptime_int) {
            v = .{ .integer = @intCast(value) };
        } else {
            @compileError("unsupported root txn JSON value type");
        }
        obj.object.put(self.alloc, key, v) catch {
            if (copied_string) |s| self.alloc.free(s);
            return Error.OutOfMemory;
        };
    }

    /// Validate commitSha256 over every other field and return the parsed
    /// bundle.  Caller owns parsed.deinit().
    pub fn readValidBundle(self: *Transaction, w: []const u8) !util.Parsed {
        const p = try self.artifactPath(w, "commit-bundle.json");
        defer self.alloc.free(p);
        var parsed = readJsonOwned(self.alloc, p) catch return Error.InvalidBundle;
        errdefer parsed.deinit();
        const b = parsed.value;
        if (!util.isObj(b)) return Error.InvalidBundle;
        const supplied = stringField(b, "commitSha256") orelse return Error.CommitDigestMismatch;
        var base = util.objAlloc(self.alloc);
        var it = b.object.iterator();
        while (it.next()) |e| {
            if (util.eql(e.key_ptr.*, "commitSha256")) continue;
            base.object.put(self.alloc, e.key_ptr.*, e.value_ptr.*) catch return Error.OutOfMemory;
        }
        const actual = util.digestHex(self.alloc, base) catch return Error.OutOfMemory;
        if (!util.eql(&actual, supplied)) return Error.CommitDigestMismatch;
        const terminal = stringField(b, "terminalState") orelse return Error.InvalidBundle;
        if (!util.eql(terminal, "committed") and !util.eql(terminal, "rolledBack"))
            return Error.InvalidBundle;
        if (!util.isObj(util.get(b, "result") orelse .null) or
            !util.isObj(util.get(b, "receipt") orelse .null) or
            !util.isObj(util.get(b, "delivery") orelse .null))
            return Error.InvalidBundle;
        return parsed;
    }

    fn materializeArtifacts(self: *Transaction, w: []const u8, b: util.Value) Error!void {
        const next = intField(b, "nextConfigurationGeneration") orelse return Error.InvalidBundle;
        if (next < 0) return Error.InvalidBundle;
        // A durable bundle may only move the root generation forward by one
        // (commit) or leave it unchanged (rollback). Refuse to rewind a newer
        // host generation or jump over an unrelated transaction.
        const current = self.generation() catch return Error.GenerationInvalid;
        if (current != next and !(current < std.math.maxInt(i64) and current + 1 == next))
            return Error.GenerationMismatch;
        try self.writeGeneration(next);
        const result = util.get(b, "result") orelse return Error.InvalidBundle;
        const receipt = util.get(b, "receipt") orelse return Error.InvalidBundle;
        const delivery = util.get(b, "delivery") orelse return Error.InvalidBundle;

        const rp = try self.artifactPath(w, "result.json");
        defer self.alloc.free(rp);
        try writeJsonAtomic(rp, result, ARTIFACT_MODE);
        try fault("RESULT");

        const cp = try self.artifactPath(w, "receipt.json");
        defer self.alloc.free(cp);
        try writeJsonAtomic(cp, receipt, ARTIFACT_MODE);
        try fault("RECEIPT");

        try writeDeliveryAtomic(self, delivery);
        try fault("DELIVERY");
    }

    /// A bundle materialized at the generation it already produced must still
    /// be the current delivery. Otherwise it is historical (for example a
    /// rollback at the same generation was followed by a newer rollback) and
    /// replaying it would overwrite newer delivery state.
    fn ensureCurrentDeliveryMatches(self: *Transaction, b: util.Value) Error!void {
        const delivery = util.get(b, "delivery") orelse return Error.InvalidBundle;
        const req = util.get(delivery, "request") orelse return Error.InvalidBundle;
        const want = util.digestHex(self.alloc, req) catch return Error.OutOfMemory;
        const dp = try joinAlloc(self.alloc, self.cfg.delivery, "route-delivery.json");
        defer self.alloc.free(dp);
        const st = fs.statTry(dp) catch return Error.UnsafePath;
        if (st == null) return;
        if (!linux.S.ISREG(st.?.mode) or linux.S.ISLNK(st.?.mode)) return Error.UnsafePath;
        var parsed = fs.readJson(self.alloc, dp) catch return Error.InvalidBundle;
        defer parsed.deinit();
        const cur = util.get(parsed.value, "request") orelse return Error.InvalidBundle;
        const got = util.digestHex(self.alloc, cur) catch return Error.OutOfMemory;
        if (!util.eql(&want, &got)) return Error.GenerationMismatch;
    }

    /// Materialize a validated durable bundle and write terminal state last.
    pub fn materialize(self: *Transaction, w: []const u8) Error!Outcome {
        var parsed = try self.readValidBundle(w);
        errdefer parsed.deinit();
        const b = parsed.value;
        const next = intField(b, "nextConfigurationGeneration") orelse return Error.InvalidBundle;
        const terminal = stringField(b, "terminalState") orelse return Error.InvalidBundle;
        const current = self.generation() catch return Error.GenerationInvalid;
        // Only a bundle whose terminal state is already durable is a replay of
        // a completed transaction. An interrupted commit/rollback (state still
        // applied/verified/rollback-intent) must be allowed to finish even when
        // the generation was already advanced and the old delivery is still in
        // place; otherwise recovery wedges on ensureCurrentDeliveryMatches.
        const prior_state = self.readStateName(w) catch null;
        defer if (prior_state) |s| self.alloc.free(s);
        const complete_replay = if (prior_state) |s| util.eql(s, terminal) else false;
        if (current == next and complete_replay) try self.ensureCurrentDeliveryMatches(b);
        try self.materializeArtifacts(w, b);
        const commit_sha = stringField(b, "commitSha256") orelse return Error.InvalidBundle;
        var extra = util.objAlloc(self.alloc);
        try self.put(&extra, "commitSha256", commit_sha);
        try self.state(w, terminal, extra);
        try fault("TERMINAL");
        return .{
            .status = terminal,
            .result = util.get(b, "result").?,
            .receipt = util.get(b, "receipt").?,
            .parsed = parsed,
        };
    }

    pub fn materializeDid(self: *Transaction, did: []const u8) Error!Outcome {
        const w = try self.workDir(did);
        defer self.alloc.free(w);
        return self.materialize(w);
    }

    /// Execute one request.  The request must already have passed schema,
    /// duplicate-key, authorization, release and policy validation in main
    /// apply; this method checks id/generation and preserves its exact JSON in
    /// request.json and the commit digest.
    pub fn apply(
        self: *Transaction,
        request: util.Value,
        managed_path: []const u8,
        candidate_bytes: ?[]const u8,
        callbacks: Callbacks,
    ) Error!Outcome {
        if (!util.isObj(request)) return Error.InvalidRequest;
        const did = stringField(request, "recommendationId") orelse return Error.InvalidDecisionId;
        _ = try validatedId(did);
        const request_gen = intField(request, "configurationGeneration") orelse return Error.InvalidRequest;
        if (request_gen < 0) return Error.InvalidRequest;

        try self.acquire();
        defer self.deinit();

        const w = try self.workDir(did);
        defer self.alloc.free(w);
        const bundle_path = try self.artifactPath(w, "commit-bundle.json");
        defer self.alloc.free(bundle_path);
        const state_path = try self.artifactPath(w, "state.json");
        defer self.alloc.free(state_path);
        // A durable outcome is already authoritative: replay/materialization
        // must not depend on process-local mutation callbacks. It is only
        // authoritative for the SAME request and a generation that has not
        // moved past this bundle: replaying an old recommendationId must not
        // rewind the root generation or republish stale delivery.
        if (fs.exists(bundle_path)) {
            var valid = self.readValidBundle(w) catch return Error.InvalidBundle;
            defer valid.deinit();
            const b = valid.value;
            const delivery = util.get(b, "delivery") orelse return Error.InvalidBundle;
            const bundle_request = util.get(delivery, "request") orelse return Error.InvalidBundle;
            const want = util.digestHex(self.alloc, request) catch return Error.OutOfMemory;
            const got = util.digestHex(self.alloc, bundle_request) catch return Error.OutOfMemory;
            if (!util.eql(&want, &got)) return Error.InvalidRequest;
            const next = intField(b, "nextConfigurationGeneration") orelse return Error.InvalidBundle;
            const current = self.generation() catch return Error.GenerationInvalid;
            if (current > next) return Error.GenerationMismatch;
            if (current < next and current != request_gen) return Error.GenerationMismatch;
            return self.materialize(w);
        }
        if (callbacks.apply == null or callbacks.verify == null)
            return Error.CallbacksRequired;

        assertDirectoryIfExists(self.cfg.root) catch return Error.UnsafePath;
        fs.mkdirp(self.cfg.root) catch return Error.Io;
        var started = fs.exists(state_path);
        // Failures before the first durable state write (generation mismatch,
        // unsafe path, backup I/O) never mutated the host. Leaving an empty
        // work directory behind would make scanRecoveryState report an unsafe
        // transaction forever and wedge every later apply.
        errdefer if (!started and !fs.exists(state_path)) {
            _ = fs.removeTree(w) catch {};
        };
        try mkdirMode(w, WORKDIR_MODE);
        const old = self.generation() catch {
            started = true;
            self.state(w, "rollback-intent", null) catch {};
            return self.markUnverified(w);
        };
        if (old > std.math.maxInt(i64) - 1) return Error.GenerationInvalid;
        if (old != request_gen) {
            // A generation conflict before any mutation leaves only an empty
            // work directory; remove it so recovery does not stay wedged.
            return Error.GenerationMismatch;
        }

        try assertSafeParent(managed_path);
        const managed_st = fs.statTry(managed_path) catch {
            self.state(w, "rollback-intent", null) catch {};
            return self.markUnverified(w);
        };
        const existed = managed_st != null;
        if (managed_st) |st| {
            if (!linux.S.ISREG(st.mode) or linux.S.ISLNK(st.mode)) return Error.UnsafePath;
        }
        const backup = try self.backupPath(w);
        defer self.alloc.free(backup);
        if (existed and !fs.exists(backup)) {
            const bytes = readSmallOwned(self.alloc, managed_path, MAX_BACKUP_BYTES) catch return Error.Io;
            defer self.alloc.free(bytes);
            try writeBytesAtomic(backup, bytes, PRIVATE_MODE);
        }
        if (existed) {
            const managed_hex = fs.fileSha256NoFollow(managed_path) catch return Error.Io;
            const backup_hex = fs.fileSha256NoFollow(backup) catch return Error.BackupMissing;
            if (!util.eql(&managed_hex, &backup_hex)) return Error.BackupDigestMismatch;
        }
        const backup_sha = if (existed) blk: {
            const hex = fs.fileSha256NoFollow(backup) catch return Error.BackupMissing;
            break :blk hex;
        } else null;

        var meta = util.objAlloc(self.alloc);
        try self.put(&meta, "schemaVersion", 1);
        try self.put(&meta, "managedExisted", existed);
        try self.put(&meta, "managedPath", managed_path);
        if (backup_sha) |hex| try self.put(&meta, "backupSha256", &hex) else try self.put(&meta, "backupSha256", .null);
        try self.put(&meta, "oldGeneration", old);
        try self.put(&meta, "newGeneration", old + 1);
        const mp = try self.artifactPath(w, "backup-metadata.json");
        defer self.alloc.free(mp);
        try writeJsonAtomic(mp, meta, PRIVATE_MODE);

        const rp = try self.artifactPath(w, "request.json");
        defer self.alloc.free(rp);
        try writeJsonAtomic(rp, request, PRIVATE_MODE);
        try self.state(w, "prepared", null);
        started = true;
        try fault("PREPARED");

        if (candidate_bytes) |bytes| {
            const cp = try self.artifactPath(w, "candidate.json");
            defer self.alloc.free(cp);
            try writeBytesAtomic(cp, bytes, PRIVATE_MODE);
        }
        if (callbacks.pre_verify) |verify| {
            const cp = try self.artifactPath(w, "candidate.json");
            defer self.alloc.free(cp);
            if (!verify(callbacks.pre_verify_ctx, cp)) {
                // Pre-verification is outside rollback: no live mutation has
                // occurred.  Preserve Python's removal of the scratch workdir.
                _ = fs.removeTree(w) catch {};
                return Error.PreVerifyFailed;
            }
        }
        try fault("PRE_VERIFY");

        var rollback_exc: anyerror = Error.VerifyFailed;
        var failed = false;
        try self.state(w, "applying", null);
        fault("APPLYING") catch {
            failed = true;
            rollback_exc = Error.FaultInjected;
        };
        if (!failed) {
            if (callbacks.apply) |apply_fn| {
                apply_fn(callbacks.apply_ctx) catch |err| {
                    failed = true;
                    rollback_exc = err;
                };
            }
        }
        if (!failed) {
            fault("MANAGED_MUTATION") catch {
                failed = true;
                rollback_exc = Error.FaultInjected;
            };
        }
        if (!failed) {
            if (callbacks.restart) |restart| {
                if (!restart(callbacks.restart_ctx)) {
                    failed = true;
                    rollback_exc = Error.RestartFailed;
                }
            }
        }
        if (!failed) {
            try self.state(w, "applied", null);
            fault("APPLIED") catch {
                failed = true;
                rollback_exc = Error.FaultInjected;
            };
        }
        if (!failed and callbacks.verify != null) {
            if (!callbacks.verify.?(callbacks.verify_ctx)) {
                failed = true;
                rollback_exc = Error.VerifyFailed;
            }
        }
        if (!failed) {
            try self.state(w, "verified", null);
            fault("VERIFIED") catch {
                failed = true;
                rollback_exc = Error.FaultInjected;
            };
        }
        if (!failed) {
            try self.state(w, "commit-intent", null);
            fault("COMMIT_INTENT") catch {
                failed = true;
                rollback_exc = Error.FaultInjected;
            };
        }
        if (!failed) {
            if (callbacks.commit_hook) |hook| {
                hook(callbacks.commit_hook_ctx) catch |err| {
                    failed = true;
                    rollback_exc = err;
                };
            }
        }
        if (failed) return self.rollback(w, managed_path, old, request, callbacks, rollback_exc);

        const bundle = try self.buildBundle(did, request, old, "committed", "success");
        try writeJsonAtomic(bundle_path, bundle, ARTIFACT_MODE);
        if (failAfterCommitBundle()) return Error.FaultInjected;
        return self.materialize(w);
    }

    fn expectedManaged(self: *Transaction, w: []const u8, meta: util.Value) Error![]u8 {
        _ = w;
        const recorded = stringField(meta, "managedPath") orelse return Error.InvalidMetadata;
        if (recorded.len == 0 or recorded[0] != '/') return Error.UnsafePath;
        for (recorded) |c| if (c == 0) return Error.UnsafePath;
        // Never let a mutable transaction record choose an arbitrary restore
        // destination.  The privileged caller must bind recovery to the same
        // fixed managed-config path that apply authorization already checked.
        const expected = self.cfg.expected_managed_path orelse return Error.UnsafePath;
        if (!util.eql(recorded, expected)) return Error.UnsafePath;
        try assertSafeParent(recorded);
        return self.alloc.dupe(u8, recorded) catch Error.OutOfMemory;
    }

    fn verifyRestoredBytes(_: *Transaction, managed: []const u8, backup: []const u8, existed: bool) Error!void {
        if (!existed) {
            if (fs.exists(managed)) return Error.RestoreFailed;
            return;
        }
        const managed_hex = fs.fileSha256NoFollow(managed) catch return Error.RestoreFailed;
        const backup_hex = fs.fileSha256NoFollow(backup) catch return Error.BackupMissing;
        if (!util.eql(&managed_hex, &backup_hex)) return Error.BackupDigestMismatch;
    }

    fn restoreManaged(self: *Transaction, w: []const u8, managed: []const u8, existed: bool, meta: util.Value) Error!void {
        const backup = try self.backupPath(w);
        defer self.alloc.free(backup);
        if (existed) {
            // New transactions bind the backup in metadata.  Legacy v1
            // transactions predate that field; accept the missing digest for
            // upgrade recovery, then prove restored bytes against the backup.
            if (stringField(meta, "backupSha256")) |expected| {
                const actual = fs.fileSha256NoFollow(backup) catch return Error.BackupMissing;
                if (!util.eql(&actual, expected)) return Error.BackupDigestMismatch;
            }
            const bytes = readSmallOwned(self.alloc, backup, MAX_BACKUP_BYTES) catch return Error.Io;
            defer self.alloc.free(bytes);
            try writeBytesAtomic(managed, bytes, MANAGED_MODE);
        } else {
            if (fs.statTry(managed) catch return Error.UnsafePath) |st| {
                if (!linux.S.ISREG(st.mode) or linux.S.ISLNK(st.mode)) return Error.UnsafePath;
                fs.unlinkStrict(managed) catch return Error.Io;
                fs.fsyncDir(fs.dirname(managed)) catch return Error.Io;
            }
        }
        try fault("MANAGED_RESTORE");
    }

    fn rollback(
        self: *Transaction,
        w: []const u8,
        managed: []const u8,
        old: i64,
        request: util.Value,
        callbacks: Callbacks,
        cause: anyerror,
    ) Error!Outcome {
        _ = &cause;
        self.state(w, "rollback-intent", null) catch return self.markUnverified(w);
        fault("ROLLBACK_INTENT") catch return self.markUnverified(w);

        const meta_parsed = self.readMetadata(w) catch return self.markUnverified(w);
        var meta = meta_parsed;
        defer meta.deinit();
        const existed = util.getBool(meta.value, "managedExisted") orelse return self.markUnverified(w);
        const recorded_old = intField(meta.value, "oldGeneration") orelse return self.markUnverified(w);
        if (recorded_old != old) return self.markUnverified(w);

        self.restoreManaged(w, managed, existed, meta.value) catch return self.markUnverified(w);
        if (callbacks.restart) |restart| {
            if (!restart(callbacks.restart_ctx)) return self.markUnverified(w);
        }
        self.writeGeneration(old) catch return self.markUnverified(w);
        fault("GENERATION_RESTORE") catch return self.markUnverified(w);
        const backup = self.backupPath(w) catch return self.markUnverified(w);
        defer self.alloc.free(backup);
        self.verifyRestoredBytes(managed, backup, existed) catch return self.markUnverified(w);
        if (callbacks.rollback_hook) |hook| {
            hook(callbacks.rollback_hook_ctx) catch return self.markUnverified(w);
        }

        const did = stringField(request, "recommendationId") orelse return self.markUnverified(w);
        const bundle = self.buildBundle(did, request, old, "rolledBack", "rolledBack") catch return self.markUnverified(w);
        const bp = self.artifactPath(w, "commit-bundle.json") catch return self.markUnverified(w);
        defer self.alloc.free(bp);
        writeJsonAtomic(bp, bundle, ARTIFACT_MODE) catch return self.markUnverified(w);
        fault("ROLLBACK_BUNDLE") catch return self.markUnverified(w);
        self.materializeArtifacts(w, bundle) catch return self.markUnverified(w);
        const sha = stringField(bundle, "commitSha256") orelse return self.markUnverified(w);
        var extra = util.objAlloc(self.alloc);
        self.put(&extra, "commitSha256", sha) catch return self.markUnverified(w);
        self.state(w, "rolledBack", extra) catch return self.markUnverified(w);
        fault("TERMINAL") catch return self.markUnverified(w);

        // Re-read through materialize's digest boundary so returned values and
        // persisted artifacts always describe the same durable bundle.
        return self.materialize(w) catch self.markUnverified(w);
    }

    fn markUnverified(self: *Transaction, w: []const u8) Error!Outcome {
        self.state(w, "rollbackUnverified", null) catch {};
        return Error.RollbackUnverified;
    }

    fn rollbackRecover(self: *Transaction, w: []const u8, state_name: []const u8) Error!void {
        var req_parsed = try self.readRequest(w);
        defer req_parsed.deinit();
        const request = req_parsed.value;
        const did = stringField(request, "recommendationId") orelse return Error.InvalidRequest;
        _ = try validatedId(did);

        var meta_parsed = try self.readMetadata(w);
        defer meta_parsed.deinit();
        const meta = meta_parsed.value;
        const existed = util.getBool(meta, "managedExisted") orelse return Error.InvalidMetadata;
        const old = intField(meta, "oldGeneration") orelse return Error.InvalidMetadata;
        if (old < 0) return Error.InvalidMetadata;
        // Intermediate transactions have not durably advanced generation yet.
        // If root generation changed underneath them, do not overwrite a
        // newer host state; leave the transaction for explicit inspection.
        if (try self.generation() != old) return Error.GenerationMismatch;
        const managed = try self.expectedManaged(w, meta);
        defer self.alloc.free(managed);

        // `prepared` is written before any live mutation, so the managed file
        // and the running service still hold the old bytes and recovery is pure
        // bookkeeping.  Every later state may already have restarted the
        // service with the new config: restoring bytes without driving the real
        // restart would report a clean rollback while the daemon keeps serving
        // the new configuration.  Such a recovery must stay fail-closed.
        const mutated = !util.eql(state_name, "prepared");
        if (mutated and self.recovery_restart == null) return Error.RestartRequired;

        const backup = try self.backupPath(w);
        defer self.alloc.free(backup);
        try self.restoreManaged(w, managed, existed, meta);
        // Prove the restored bytes against the private backup before the
        // service is allowed to load them.
        try self.verifyRestoredBytes(managed, backup, existed);
        if (mutated) {
            const restart = self.recovery_restart.?;
            if (!restart(self.recovery_restart_ctx)) return Error.RestartFailed;
        }
        try self.writeGeneration(old);
        if (try self.generation() != old) return Error.GenerationInvalid;

        const bundle = try self.buildBundle(did, request, old, "rolledBack", "rolledBack");
        const bp = try self.artifactPath(w, "commit-bundle.json");
        defer self.alloc.free(bp);
        try writeJsonAtomic(bp, bundle, ARTIFACT_MODE);
        try self.materializeArtifacts(w, bundle);
        const sha = stringField(bundle, "commitSha256") orelse return Error.InvalidBundle;
        var extra = util.objAlloc(self.alloc);
        try self.put(&extra, "commitSha256", sha);
        try self.state(w, "rolledBack", extra);
    }

    pub fn setRecoveryRestart(self: *Transaction, restart: ?RestartFn, ctx: ?*anyopaque) void {
        self.recovery_restart = restart;
        self.recovery_restart_ctx = ctx;
    }

    fn recoverOne(self: *Transaction, name: []const u8) Error!bool {
        const w = try joinAlloc(self.alloc, self.cfg.root, name);
        defer self.alloc.free(w);
        const bp = try self.artifactPath(w, "commit-bundle.json");
        defer self.alloc.free(bp);
        if (fs.exists(bp)) {
            var valid = self.readValidBundle(w) catch {
                self.state(w, "rollbackUnverified", null) catch {};
                return true;
            };
            defer valid.deinit();
            const terminal = stringField(valid.value, "terminalState").?;
            const rp = try self.artifactPath(w, "result.json");
            defer self.alloc.free(rp);
            const cp = try self.artifactPath(w, "receipt.json");
            defer self.alloc.free(cp);
            const current_state = self.readStateName(w) catch null;
            const same_terminal = if (current_state) |s| blk: {
                defer self.alloc.free(s);
                break :blk util.eql(s, terminal);
            } else false;
            // Do not re-publish complete historical bundles: doing so in
            // hash-directory order could overwrite the latest delivery and
            // move the root generation backwards.  The shared delivery file
            // is deliberately NOT a reason to republish old history.  A
            // missing own result/receipt or an interrupted terminal write
            // still requires materialization below.
            if (same_terminal and fs.isRegularNoFollow(rp) and fs.isRegularNoFollow(cp))
                return true;
            _ = self.materialize(w) catch {
                self.state(w, "rollbackUnverified", null) catch {};
                return true;
            };
            return true;
        }
        const sp = try self.artifactPath(w, "state.json");
        defer self.alloc.free(sp);
        if (!fs.isRegularNoFollow(sp)) return false;
        const state_name = (try self.readStateName(w)) orelse return false;
        defer self.alloc.free(state_name);
        if (isRecoverable(state_name) or isTerminal(state_name)) {
            self.rollbackRecover(w, state_name) catch {
                self.state(w, "rollbackUnverified", null) catch {};
            };
            return true;
        }
        return false;
    }

    /// Privileged recovery.  Returns hashed work-dir names that were acted on,
    /// including ones left at rollbackUnverified (matching Python recovery).
    pub fn recoverAll(self: *Transaction) Error![][]u8 {
        const root_st = fs.statTry(self.cfg.root) catch return Error.UnsafePath;
        if (root_st == null) return self.alloc.alloc([]u8, 0) catch Error.OutOfMemory;
        if (!linux.S.ISDIR(root_st.?.mode) or linux.S.ISLNK(root_st.?.mode)) return Error.UnsafePath;
        try self.acquire();
        defer self.deinit();
        var out = std.array_list.Managed([]u8).init(self.alloc);
        errdefer {
            for (out.items) |n| self.alloc.free(n);
            out.deinit();
        }
        const names = fs.listNamesStrict(self.alloc, self.cfg.root) catch |err| switch (err) {
            fs.FsError.FileNotFound => return out.toOwnedSlice() catch Error.OutOfMemory,
            else => return Error.Io,
        };
        defer {
            for (names) |n| self.alloc.free(n);
            self.alloc.free(names);
        }
        std.mem.sort([]u8, names, {}, struct {
            fn lt(_: void, a: []const u8, b: []const u8) bool {
                return std.mem.lessThan(u8, a, b);
            }
        }.lt);
        for (names) |name| {
            if (util.startsWith(name, ".upgrade-")) continue;
            const w = joinAlloc(self.alloc, self.cfg.root, name) catch return Error.OutOfMemory;
            defer self.alloc.free(w);
            const st = fs.statTry(w) catch continue;
            if (st == null or !linux.S.ISDIR(st.?.mode) or linux.S.ISLNK(st.?.mode)) continue;
            if (try self.recoverOne(name)) {
                const owned = self.alloc.dupe(u8, name) catch return Error.OutOfMemory;
                out.append(owned) catch {
                    self.alloc.free(owned);
                    return Error.OutOfMemory;
                };
            }
        }
        return out.toOwnedSlice() catch Error.OutOfMemory;
    }

    /// Strictly read-only classification for the unprivileged Runtime.  This
    /// function takes no lock, creates no directories and never updates atime
    /// through writes (reads may update atime according to host mount policy;
    /// no transaction bytes or mtimes are changed).
    pub fn scanRecoveryState(self: *Transaction) Error!Scan {
        var entries = std.array_list.Managed(ScanReport).init(self.alloc);
        errdefer {
            for (entries.items) |e| {
                self.alloc.free(e.work_dir);
                if (e.state) |s| self.alloc.free(s);
            }
            entries.deinit();
        }
        const names = fs.listNamesStrict(self.alloc, self.cfg.root) catch |err| switch (err) {
            fs.FsError.FileNotFound => return .{ .entries = &.{} },
            else => return Error.Io,
        };
        defer {
            for (names) |n| self.alloc.free(n);
            self.alloc.free(names);
        }
        std.mem.sort([]u8, names, {}, struct {
            fn lt(_: void, a: []const u8, b: []const u8) bool {
                return std.mem.lessThan(u8, a, b);
            }
        }.lt);
        for (names) |name| {
            if (util.startsWith(name, ".upgrade-")) continue;
            const w = joinAlloc(self.alloc, self.cfg.root, name) catch return Error.OutOfMemory;
            defer self.alloc.free(w);
            const st = fs.statTry(w) catch return Error.Io;
            if (st == null) continue;
            if (linux.S.ISLNK(st.?.mode)) return Error.UnsafePath;
            if (!linux.S.ISDIR(st.?.mode)) continue;

            const state_name = self.readStateName(w) catch null;
            const bp = joinAlloc(self.alloc, w, "commit-bundle.json") catch return Error.OutOfMemory;
            defer self.alloc.free(bp);
            const rp = joinAlloc(self.alloc, w, "result.json") catch return Error.OutOfMemory;
            defer self.alloc.free(rp);
            const cp = joinAlloc(self.alloc, w, "receipt.json") catch return Error.OutOfMemory;
            defer self.alloc.free(cp);
            const has_bundle = fs.isRegularNoFollow(bp);
            const has_result = fs.isRegularNoFollow(rp);
            const has_receipt = fs.isRegularNoFollow(cp);
            var safe = false;
            var unsafe = false;
            if (state_name) |s| {
                if (util.eql(s, "rollbackUnverified")) {
                    unsafe = true;
                } else if (isTerminal(s) and has_bundle and has_result and has_receipt) {
                    safe = true;
                }
            } else {
                unsafe = true;
            }
            const owned_name = self.alloc.dupe(u8, name) catch return Error.OutOfMemory;
            entries.append(.{
                .work_dir = owned_name,
                .state = state_name,
                .commit_bundle = has_bundle,
                .result = has_result,
                .receipt = has_receipt,
                .safe = safe,
                .unsafe = unsafe,
                .recovery_required = !safe,
            }) catch return Error.OutOfMemory;
        }
        return .{ .entries = entries.toOwnedSlice() catch return Error.OutOfMemory };
    }
};

/// Stable auto outcome id: sha256(canonical {recommendationId,
/// configurationGeneration, requestSha256}); null for non-auto requests.
pub fn autoOutcomeIdFor(alloc: Allocator, request: util.Value) Error!?[64]u8 {
    if (!util.isObj(request)) return null;
    if (!util.eql(util.getStr(request, "applyType") orelse "", "auto")) return null;
    var body = util.objAlloc(alloc);
    inline for (.{ "recommendationId", "configurationGeneration", "requestSha256" }) |key| {
        body.object.put(alloc, key, util.get(request, key) orelse .null) catch return Error.OutOfMemory;
    }
    return util.digestHex(alloc, body) catch Error.OutOfMemory;
}

test "decision work directory is canonical digest and ids cannot escape" {
    try std.testing.expectEqualStrings("e3084b03208b59da137aed97ceb7e83050ca0a86f729779a7093fd226f5bf110", &workDirName("d-1"));
    try std.testing.expect(validId("ABC_def-129"));
    try std.testing.expect(!validId("../x"));
    try std.testing.expect(!validId("a/b"));
    try std.testing.expect(!validId("a b"));
    try std.testing.expect(!validId(""));
    var long_id: [129]u8 = undefined;
    @memset(&long_id, 'x');
    try std.testing.expect(!validId(&long_id));
}

const TestHost = struct {
    alloc: Allocator,
    base: []u8,
    managed: []u8,
    generation: []u8,
    root: []u8,
    delivery: []u8,
    live: []u8,
    restart_ok: bool = true,
    restart_count: usize = 0,
    verify_ok: bool = true,

    fn init(alloc: Allocator) !*TestHost {
        const host = try alloc.create(TestHost);
        const tmp = try util.testTmpDir(alloc, "root-txn");
        host.* = .{
            .alloc = alloc,
            .base = tmp,
            .managed = try std.fmt.allocPrint(alloc, "{s}/managed.json", .{tmp}),
            .generation = try std.fmt.allocPrint(alloc, "{s}/generation", .{tmp}),
            .root = try std.fmt.allocPrint(alloc, "{s}/tx", .{tmp}),
            .delivery = try std.fmt.allocPrint(alloc, "{s}/delivery", .{tmp}),
            .live = try std.fmt.allocPrint(alloc, "{s}/live", .{tmp}),
        };
        try fs.writeAtomic(host.managed, "old", 0o640);
        try fs.writeAtomic(host.live, "old", 0o640);
        try fs.writeAtomic(host.generation, "1\n", 0o640);
        return host;
    }

    fn deinit(self: *TestHost) void {
        _ = fs.removeTree(self.base) catch {};
        self.alloc.free(self.managed);
        self.alloc.free(self.generation);
        self.alloc.free(self.root);
        self.alloc.free(self.delivery);
        self.alloc.free(self.live);
        self.alloc.free(self.base);
        self.alloc.destroy(self);
    }

    fn txn(self: *TestHost) Transaction {
        return Transaction.init(self.alloc, .{
            .root = self.root,
            .delivery = self.delivery,
            .generation_file = self.generation,
            .expected_managed_path = self.managed,
        });
    }

    fn applyCtx(ctx: ?*anyopaque) anyerror!void {
        const host: *TestHost = @ptrCast(@alignCast(ctx.?));
        try fs.writeAtomic(host.managed, "new", 0o640);
        try fs.writeAtomic(host.live, "new", 0o640);
    }

    fn verifyCtx(ctx: ?*anyopaque) bool {
        const host: *TestHost = @ptrCast(@alignCast(ctx.?));
        if (!host.verify_ok) return false;
        const a = fs.readFileAlloc(host.alloc, host.managed, 1024) catch return false;
        defer host.alloc.free(a);
        const b = fs.readFileAlloc(host.alloc, host.live, 1024) catch return false;
        defer host.alloc.free(b);
        return util.eql(a, b) and util.eql(a, "new");
    }

    fn restartCtx(ctx: ?*anyopaque) bool {
        const host: *TestHost = @ptrCast(@alignCast(ctx.?));
        host.restart_count += 1;
        if (!host.restart_ok) return false;
        const bytes = fs.readFileAlloc(host.alloc, host.managed, 1024) catch return false;
        defer host.alloc.free(bytes);
        fs.writeAtomic(host.live, bytes, 0o640) catch return false;
        return true;
    }

    fn callbacks(self: *TestHost) Callbacks {
        return .{
            .apply = applyCtx,
            .apply_ctx = self,
            .verify = verifyCtx,
            .verify_ctx = self,
            .restart = restartCtx,
            .restart_ctx = self,
        };
    }

    fn read(self: *TestHost, path: []const u8) ![]u8 {
        return fs.readFileAlloc(self.alloc, path, 1024 * 1024);
    }

    fn work(self: *TestHost, did: []const u8) ![]u8 {
        const hash = workDirName(did);
        return std.fmt.allocPrint(self.alloc, "{s}/{s}", .{ self.root, &hash });
    }

    fn stateName(self: *TestHost, did: []const u8) ![]u8 {
        const w = try self.work(did);
        defer self.alloc.free(w);
        const p = try std.fmt.allocPrint(self.alloc, "{s}/state.json", .{w});
        defer self.alloc.free(p);
        var parsed = try fs.readJson(self.alloc, p);
        defer parsed.deinit();
        const s = util.getStr(parsed.value, "state").?;
        return self.alloc.dupe(u8, s);
    }

    fn assertFile(self: *TestHost, path: []const u8, want: []const u8) !void {
        const got = try self.read(path);
        defer self.alloc.free(got);
        try std.testing.expectEqualStrings(want, got);
    }
};

fn testRequest(alloc: Allocator, did: []const u8) !util.Parsed {
    const text = try std.fmt.allocPrint(alloc, "{{\"schemaVersion\":2,\"recommendationId\":\"{s}\",\"configurationGeneration\":1,\"applyType\":\"manual\"}}", .{did});
    defer alloc.free(text);
    return util.parse(alloc, text);
}

test "root txn commits canonical bundle, generation and delivery" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    setTestNowForTest(1700000000);
    defer setTestNowForTest(null);
    const host = try TestHost.init(a);
    defer host.deinit();
    var tx = host.txn();
    const req = try testRequest(a, "d-1");
    var out = try tx.apply(req.value, host.managed, null, host.callbacks());
    defer out.deinit();
    try std.testing.expectEqualStrings("committed", out.status);
    const result_sha = util.getStr(out.result, "resultSha256").?;
    try std.testing.expectEqualStrings("7dbd95a44b9d42e85c099ac63b0a22c3316269d0cca955ce2eb3e5b277dc0ed3", result_sha);
    try std.testing.expectEqualStrings("985326aa80b36bf712fcbc563791b30260802da4f64b347c0bcb2225699c6e03", util.getStr(out.receipt, "transactionSha256").?);
    const w0 = try host.work("d-1");
    defer a.free(w0);
    const bp0 = try std.fmt.allocPrint(a, "{s}/commit-bundle.json", .{w0});
    defer a.free(bp0);
    var parsed_bundle = try fs.readJson(a, bp0);
    defer parsed_bundle.deinit();
    try std.testing.expectEqualStrings("ab9b25ae7ef834be7ed38aa9d971a35ee0d7a4636f5fda52e888a40f706cbd70", util.getStr(parsed_bundle.value, "commitSha256").?);
    try host.assertFile(host.managed, "new");
    try host.assertFile(host.generation, "2\n");
    const state = try host.stateName("d-1");
    defer a.free(state);
    try std.testing.expectEqualStrings("committed", state);
    const w = try host.work("d-1");
    defer a.free(w);
    for ([_][]const u8{ "commit-bundle.json", "result.json", "receipt.json" }) |name| {
        const p = try std.fmt.allocPrint(a, "{s}/{s}", .{ w, name });
        defer a.free(p);
        try std.testing.expect(fs.isRegularNoFollow(p));
    }
    const delivery = try std.fmt.allocPrint(a, "{s}/route-delivery.json", .{host.delivery});
    defer a.free(delivery);
    try std.testing.expect(fs.isRegularNoFollow(delivery));
    var scan = try tx.scanRecoveryState();
    defer scan.deinit(a);
    try std.testing.expectEqual(@as(usize, 1), scan.entries.len);
    try std.testing.expect(scan.entries[0].safe);
    try std.testing.expect(!scan.entries[0].recovery_required);
}

test "root txn verification failure rolls back managed file and generation" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const host = try TestHost.init(a);
    defer host.deinit();
    host.verify_ok = false;
    var tx = host.txn();
    const req = try testRequest(a, "d-rollback");
    var out = try tx.apply(req.value, host.managed, null, host.callbacks());
    defer out.deinit();
    try std.testing.expectEqualStrings("rolledBack", out.status);
    try host.assertFile(host.managed, "old");
    try host.assertFile(host.live, "old");
    try host.assertFile(host.generation, "1\n");
    const state = try host.stateName("d-rollback");
    defer a.free(state);
    try std.testing.expectEqualStrings("rolledBack", state);
}

test "root txn refuses missing apply/verify callbacks without creating workdir" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const host = try TestHost.init(a);
    defer host.deinit();
    var tx = host.txn();
    const req = try testRequest(a, "d-callbacks");
    try std.testing.expectError(Error.CallbacksRequired, tx.apply(req.value, host.managed, null, .{}));
    const w = try host.work("d-callbacks");
    defer a.free(w);
    try std.testing.expect(!fs.exists(w));
    try host.assertFile(host.managed, "old");
    try host.assertFile(host.generation, "1\n");
}

test "root txn scan is read-only and marks missing state unsafe" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const host = try TestHost.init(a);
    defer host.deinit();
    try fs.mkdirp(host.root);
    const w = try std.fmt.allocPrint(a, "{s}/some-dir", .{host.root});
    defer a.free(w);
    try fs.mkdirp(w);
    const sp = try std.fmt.allocPrint(a, "{s}/state.json", .{w});
    defer a.free(sp);
    try fs.writeAtomic(sp, "{\"state\":\"applied\"}\n", 0o640);
    const before = try fs.fileSha256NoFollow(sp);
    var tx = host.txn();
    var scan = try tx.scanRecoveryState();
    defer scan.deinit(a);
    try std.testing.expectEqual(@as(usize, 1), scan.entries.len);
    try std.testing.expect(!scan.entries[0].safe);
    try std.testing.expect(scan.entries[0].recovery_required);
    const after = try fs.fileSha256NoFollow(sp);
    try std.testing.expectEqualStrings(&before, &after);
    try host.assertFile(host.generation, "1\n");
}

test "root txn recovers every legacy intermediate state" {
    const states = [_][]const u8{
        "prepared",        "applying",           "applied", "verified", "commit-intent",
        "rollback-intent", "rollbackUnverified",
    };
    for (states) |state_name| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const host = try TestHost.init(a);
        defer host.deinit();
        var tx = host.txn();
        tx.setRecoveryRestart(TestHost.restartCtx, host);
        const did = "d-legacy";
        const w = try host.work(did);
        defer a.free(w);
        try fs.mkdirp(w);
        const req_path = try std.fmt.allocPrint(a, "{s}/request.json", .{w});
        defer a.free(req_path);
        try fs.writeAtomic(req_path, "{\"recommendationId\":\"d-legacy\",\"configurationGeneration\":1}\n", 0o600);
        const meta_path = try std.fmt.allocPrint(a, "{s}/backup-metadata.json", .{w});
        defer a.free(meta_path);
        const meta = try std.fmt.allocPrint(a, "{{\"managedExisted\":true,\"managedPath\":\"{s}\",\"oldGeneration\":1,\"newGeneration\":2}}\n", .{host.managed});
        defer a.free(meta);
        try fs.writeAtomic(meta_path, meta, 0o600);
        const backup = try std.fmt.allocPrint(a, "{s}/managed.backup", .{w});
        defer a.free(backup);
        try fs.writeAtomic(backup, "old", 0o600);
        const sp = try std.fmt.allocPrint(a, "{s}/state.json", .{w});
        defer a.free(sp);
        const state_bytes = try std.fmt.allocPrint(a, "{{\"schemaVersion\":1,\"state\":\"{s}\"}}\n", .{state_name});
        defer a.free(state_bytes);
        try fs.writeAtomic(sp, state_bytes, 0o640);
        if (!util.eql(state_name, "prepared")) try fs.writeAtomic(host.managed, "partial", 0o640);

        const recovered = try tx.recoverAll();
        defer {
            for (recovered) |n| a.free(n);
            a.free(recovered);
        }
        try std.testing.expectEqual(@as(usize, 1), recovered.len);
        try host.assertFile(host.managed, "old");
        try host.assertFile(host.generation, "1\n");
        const final_state = try host.stateName(did);
        defer a.free(final_state);
        try std.testing.expectEqualStrings("rolledBack", final_state);
        const bp = try std.fmt.allocPrint(a, "{s}/commit-bundle.json", .{w});
        defer a.free(bp);
        try std.testing.expect(fs.isRegularNoFollow(bp));
    }
}

/// Seed a crash-interrupted transaction that never wrote a commit bundle.
fn seedIntermediate(host: *TestHost, a: Allocator, did: []const u8, state_name: []const u8) ![]u8 {
    const w = try host.work(did);
    try fs.mkdirp(w);
    const req_path = try std.fmt.allocPrint(a, "{s}/request.json", .{w});
    try fs.writeAtomic(req_path, try std.fmt.allocPrint(a, "{{\"recommendationId\":\"{s}\",\"configurationGeneration\":1}}\n", .{did}), 0o600);
    const meta_path = try std.fmt.allocPrint(a, "{s}/backup-metadata.json", .{w});
    try fs.writeAtomic(meta_path, try std.fmt.allocPrint(a, "{{\"managedExisted\":true,\"managedPath\":\"{s}\",\"oldGeneration\":1,\"newGeneration\":2}}\n", .{host.managed}), 0o600);
    const backup = try std.fmt.allocPrint(a, "{s}/managed.backup", .{w});
    try fs.writeAtomic(backup, "old", 0o600);
    const sp = try std.fmt.allocPrint(a, "{s}/state.json", .{w});
    try fs.writeAtomic(sp, try std.fmt.allocPrint(a, "{{\"schemaVersion\":1,\"state\":\"{s}\"}}\n", .{state_name}), 0o640);
    if (!util.eql(state_name, "prepared")) {
        try fs.writeAtomic(host.managed, "new", 0o640);
        try fs.writeAtomic(host.live, "new", 0o640);
    }
    return w;
}

test "root txn recovery without a restart callback stays fail-closed" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const host = try TestHost.init(a);
    defer host.deinit();
    var tx = host.txn();
    const w = try seedIntermediate(host, a, "d-no-restart", "applied");
    const recovered = try tx.recoverAll();
    defer {
        for (recovered) |n| a.free(n);
        a.free(recovered);
    }
    try std.testing.expectEqual(@as(usize, 1), recovered.len);
    // No restart callback: the rollback cannot be proven against the live
    // service, so the transaction must stay unverified instead of reporting a
    // clean rolledBack while the daemon still runs the new configuration.
    const state = try host.stateName("d-no-restart");
    try std.testing.expectEqualStrings("rollbackUnverified", state);
    try std.testing.expectEqual(@as(usize, 0), host.restart_count);
    const bp = try std.fmt.allocPrint(a, "{s}/commit-bundle.json", .{w});
    try std.testing.expect(!fs.exists(bp));
    var scan = try tx.scanRecoveryState();
    defer scan.deinit(a);
    try std.testing.expect(scan.entries[0].recovery_required);
}

test "root txn recovery restarts the service with the restored bytes once" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const host = try TestHost.init(a);
    defer host.deinit();
    var tx = host.txn();
    tx.setRecoveryRestart(TestHost.restartCtx, host);
    const w = try seedIntermediate(host, a, "d-recover-restart", "applied");
    try host.assertFile(host.live, "new");
    const recovered = try tx.recoverAll();
    defer {
        for (recovered) |n| a.free(n);
        a.free(recovered);
    }
    try std.testing.expectEqual(@as(usize, 1), recovered.len);
    try std.testing.expectEqual(@as(usize, 1), host.restart_count);
    try host.assertFile(host.managed, "old");
    // The live service must have been driven back to the restored config.
    try host.assertFile(host.live, "old");
    try host.assertFile(host.generation, "1\n");
    const state = try host.stateName("d-recover-restart");
    try std.testing.expectEqualStrings("rolledBack", state);
    const bp = try std.fmt.allocPrint(a, "{s}/commit-bundle.json", .{w});
    try std.testing.expect(fs.isRegularNoFollow(bp));
    // A completed transaction must never restart or roll back again.
    const again = try tx.recoverAll();
    defer {
        for (again) |n| a.free(n);
        a.free(again);
    }
    try std.testing.expectEqual(@as(usize, 1), host.restart_count);
    try host.assertFile(host.live, "old");
}

test "root txn recovery restart failure keeps rollbackUnverified" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const host = try TestHost.init(a);
    defer host.deinit();
    host.restart_ok = false;
    var tx = host.txn();
    tx.setRecoveryRestart(TestHost.restartCtx, host);
    _ = try seedIntermediate(host, a, "d-recover-fail", "applied");
    const recovered = try tx.recoverAll();
    defer {
        for (recovered) |n| a.free(n);
        a.free(recovered);
    }
    try std.testing.expectEqual(@as(usize, 1), recovered.len);
    try std.testing.expectEqual(@as(usize, 1), host.restart_count);
    const state = try host.stateName("d-recover-fail");
    try std.testing.expectEqualStrings("rollbackUnverified", state);
    // The daemon still runs the new config, so the host must not pretend the
    // rollback succeeded or advance the generation backwards.
    try host.assertFile(host.generation, "1\n");
    var scan = try tx.scanRecoveryState();
    defer scan.deinit(a);
    try std.testing.expect(scan.entries[0].recovery_required);
}

test "root txn rejects tampered commit digest" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const host = try TestHost.init(a);
    defer host.deinit();
    var tx = host.txn();
    const req = try testRequest(a, "d-tamper");
    var out = try tx.apply(req.value, host.managed, null, host.callbacks());
    out.deinit();
    const w = try host.work("d-tamper");
    defer a.free(w);
    const bp = try std.fmt.allocPrint(a, "{s}/commit-bundle.json", .{w});
    defer a.free(bp);
    const data = try host.read(bp);
    defer a.free(data);
    const bad = try std.mem.replaceOwned(u8, a, data, "\"commitSha256\":\"", "\"commitSha256\":\"0");
    defer a.free(bad);
    try fs.writeAtomic(bp, bad, 0o640);
    try std.testing.expectError(Error.CommitDigestMismatch, tx.materialize(w));
}

test "root txn generation mismatch and invalid ids never mutate managed bytes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const host = try TestHost.init(a);
    defer host.deinit();
    var tx = host.txn();
    const req = try testRequest(a, "d-generation");
    const gen_ptr = req.value.object.getPtr("configurationGeneration").?;
    gen_ptr.* = .{ .integer = 2 };
    try std.testing.expectError(Error.GenerationMismatch, tx.apply(req.value, host.managed, null, host.callbacks()));
    try host.assertFile(host.managed, "old");
    try host.assertFile(host.generation, "1\n");
    const w = try host.work("d-generation");
    defer a.free(w);
    try std.testing.expect(!fs.exists(w));
    var scan = try tx.scanRecoveryState();
    defer scan.deinit(a);
    try std.testing.expectEqual(@as(usize, 0), scan.entries.len);

    const bad = try testRequest(a, "../escape");
    try std.testing.expectError(Error.InvalidDecisionId, tx.apply(bad.value, host.managed, null, host.callbacks()));
}

test "root txn single-flight lock excludes a second writer" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const host = try TestHost.init(a);
    defer host.deinit();
    var tx = host.txn();
    try tx.acquire();
    defer tx.deinit();
    const lock_path = try std.fmt.allocPrint(a, "{s}/.single-flight.lock", .{host.root});
    defer a.free(lock_path);
    try std.testing.expect((try fs.FileLock.tryAcquire(lock_path)) == null);
}

test "root txn absent root scans as empty and recover creates nothing" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const host = try TestHost.init(a);
    defer host.deinit();
    var tx = host.txn();
    var scan = try tx.scanRecoveryState();
    defer scan.deinit(a);
    try std.testing.expectEqual(@as(usize, 0), scan.entries.len);
    const recovered = try tx.recoverAll();
    defer a.free(recovered);
    try std.testing.expectEqual(@as(usize, 0), recovered.len);
    try std.testing.expect(!fs.exists(host.root));
}

test "root txn repeated materialize is idempotent" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const host = try TestHost.init(a);
    defer host.deinit();
    var tx = host.txn();
    const req = try testRequest(a, "d-repeat");
    var first = try tx.apply(req.value, host.managed, null, host.callbacks());
    first.deinit();
    var second = try tx.materializeDid("d-repeat");
    defer second.deinit();
    try std.testing.expectEqualStrings("committed", second.status);
    try host.assertFile(host.generation, "2\n");
    try host.assertFile(host.managed, "new");
}

test "root txn recovery does not republish older complete generations" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const host = try TestHost.init(a);
    defer host.deinit();
    var tx = host.txn();
    const req1 = try testRequest(a, "d-old");
    var out1 = try tx.apply(req1.value, host.managed, null, host.callbacks());
    out1.deinit();
    const req2 = try testRequest(a, "d-new");
    req2.value.object.getPtr("configurationGeneration").?.* = .{ .integer = 2 };
    var out2 = try tx.apply(req2.value, host.managed, null, host.callbacks());
    out2.deinit();
    try host.assertFile(host.generation, "3\n");

    const recovered = try tx.recoverAll();
    defer {
        for (recovered) |n| a.free(n);
        a.free(recovered);
    }
    try std.testing.expectEqual(@as(usize, 2), recovered.len);
    try host.assertFile(host.generation, "3\n");
    const dp = try std.fmt.allocPrint(a, "{s}/route-delivery.json", .{host.delivery});
    defer a.free(dp);
    var parsed = try fs.readJson(a, dp);
    defer parsed.deinit();
    const request = util.get(parsed.value, "request").?;
    try std.testing.expectEqualStrings("d-new", util.getStr(request, "recommendationId").?);
}

test "root txn replay cannot rewind generation or republish stale delivery" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const host = try TestHost.init(a);
    defer host.deinit();
    var tx = host.txn();

    const req1 = try testRequest(a, "d-old-replay");
    var out1 = try tx.apply(req1.value, host.managed, null, host.callbacks());
    out1.deinit();
    try host.assertFile(host.generation, "2\n");

    const req2 = try testRequest(a, "d-new-replay");
    req2.value.object.getPtr("configurationGeneration").?.* = .{ .integer = 2 };
    var out2 = try tx.apply(req2.value, host.managed, null, host.callbacks());
    out2.deinit();
    try host.assertFile(host.generation, "3\n");

    // Replaying the older recommendation must not move generation 3 back to 2
    // or overwrite the newer delivery with the old one.
    try std.testing.expectError(Error.GenerationMismatch, tx.apply(req1.value, host.managed, null, host.callbacks()));
    try host.assertFile(host.generation, "3\n");
    const dp = try std.fmt.allocPrint(a, "{s}/route-delivery.json", .{host.delivery});
    defer a.free(dp);
    var parsed = try fs.readJson(a, dp);
    defer parsed.deinit();
    const delivery_request = util.get(parsed.value, "request").?;
    try std.testing.expectEqualStrings("d-new-replay", util.getStr(delivery_request, "recommendationId").?);

    // A rollback at the same generation must also not be replaced by replaying
    // the earlier committed bundle whose next generation equals the current one.
    host.verify_ok = false;
    const req3 = try testRequest(a, "d-rollback-replay");
    req3.value.object.getPtr("configurationGeneration").?.* = .{ .integer = 3 };
    var out3 = try tx.apply(req3.value, host.managed, null, host.callbacks());
    out3.deinit();
    try std.testing.expectError(Error.GenerationMismatch, tx.apply(req2.value, host.managed, null, host.callbacks()));
    try host.assertFile(host.generation, "3\n");
}

fn runFaultMatrixPoint(point: []const u8, rollback_case: bool) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const host = try TestHost.init(a);
    defer host.deinit();
    var tx = host.txn();
    tx.setRecoveryRestart(TestHost.restartCtx, host);
    const did = "d-fault";
    const req = try testRequest(a, did);
    host.verify_ok = !rollback_case;
    setTestFaultForTest(point);
    const failed_outcome = tx.apply(req.value, host.managed, null, host.callbacks());
    if (failed_outcome) |out| {
        var mutable_out = out;
        mutable_out.deinit();
    } else |_| {}
    setTestFaultForTest(null);

    const recovered = try tx.recoverAll();
    defer {
        for (recovered) |n| a.free(n);
        a.free(recovered);
    }
    try std.testing.expectEqual(@as(usize, 1), recovered.len);
    const state = try host.stateName(did);
    defer a.free(state);
    const w = try host.work(did);
    defer a.free(w);
    const bp = try std.fmt.allocPrint(a, "{s}/commit-bundle.json", .{w});
    defer a.free(bp);
    if (util.eql(state, "committed")) {
        try host.assertFile(host.generation, "2\n");
        try host.assertFile(host.managed, "new");
    } else {
        try std.testing.expectEqualStrings("rolledBack", state);
        try host.assertFile(host.generation, "1\n");
        try host.assertFile(host.managed, "old");
        try host.assertFile(host.live, "old");
    }
    try std.testing.expect(fs.isRegularNoFollow(bp));
    const dp = try std.fmt.allocPrint(a, "{s}/route-delivery.json", .{host.delivery});
    defer a.free(dp);
    try std.testing.expect(fs.isRegularNoFollow(dp));
}

test "root txn commit persistence fault matrix" {
    if (!build_options.root_txn_fault_injection) return error.SkipZigTest;
    const points = [_][]const u8{
        "PREPARED", "PRE_VERIFY",    "APPLYING",            "MANAGED_MUTATION", "APPLIED",
        "VERIFIED", "COMMIT_INTENT", "AFTER_COMMIT_BUNDLE",
    };
    for (points) |point| try runFaultMatrixPoint(point, false);
}

test "root txn rollback persistence fault matrix" {
    if (!build_options.root_txn_fault_injection) return error.SkipZigTest;
    const points = [_][]const u8{
        "ROLLBACK_INTENT", "MANAGED_RESTORE", "GENERATION_RESTORE",
        "ROLLBACK_BUNDLE", "RESULT",          "RECEIPT",
        "DELIVERY",        "TERMINAL",
    };
    for (points) |point| try runFaultMatrixPoint(point, true);
}

test "auto outcome id only applies to auto requests" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const req = try util.parse(a, "{\"applyType\":\"auto\",\"recommendationId\":\"d\",\"configurationGeneration\":1,\"requestSha256\":\"abc\"}");
    const id = (try autoOutcomeIdFor(a, req.value)).?;
    const expected = util.sha256Hex("{\"configurationGeneration\":1,\"recommendationId\":\"d\",\"requestSha256\":\"abc\"}");
    try std.testing.expectEqualStrings(&expected, &id);
    const manual = try util.parse(a, "{\"applyType\":\"manual\"}");
    try std.testing.expectEqual(@as(?[64]u8, null), try autoOutcomeIdFor(a, manual.value));
}

test "root txn recovery scan rejects symlinked entries" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const host = try TestHost.init(a);
    defer host.deinit();
    try fs.mkdirp(host.root);
    const link = try std.fmt.allocPrint(a, "{s}/symlink-entry", .{host.root});
    defer a.free(link);
    const target = try a.dupeSentinel(u8, host.base, 0);
    const link_z = try a.dupeSentinel(u8, link, 0);
    if (std.os.linux.errno(std.os.linux.symlinkat(target, std.os.linux.AT.FDCWD, link_z)) != .SUCCESS)
        return error.SkipZigTest;
    var tx = host.txn();
    try std.testing.expectError(Error.UnsafePath, tx.scanRecoveryState());
}

test "root txn recovers interrupted commit and rollback with prior delivery" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const host = try TestHost.init(a);
    defer host.deinit();
    var tx = host.txn();
    const dp = try std.fmt.allocPrint(a, "{s}/route-delivery.json", .{host.delivery});
    defer a.free(dp);

    const req_a = try testRequest(a, "d-prior-delivery");
    var out_a = try tx.apply(req_a.value, host.managed, null, host.callbacks());
    out_a.deinit();
    try host.assertFile(host.generation, "2\n");
    const delivery_a = try host.read(dp);
    defer a.free(delivery_a);

    const req_b = try testRequest(a, "d-interrupted-commit");
    req_b.value.object.getPtr("configurationGeneration").?.* = .{ .integer = 2 };
    var out_b = try tx.apply(req_b.value, host.managed, null, host.callbacks());
    out_b.deinit();
    try host.assertFile(host.generation, "3\n");
    const delivery_b = try host.read(dp);
    defer a.free(delivery_b);

    // Simulate a crash after generation advanced but before delivery/terminal
    // state for B were written: old delivery A and non-terminal state remain.
    try fs.writeAtomic(dp, delivery_a, 0o640);
    const wb = try host.work("d-interrupted-commit");
    defer a.free(wb);
    const spb = try std.fmt.allocPrint(a, "{s}/state.json", .{wb});
    defer a.free(spb);
    try fs.writeAtomic(spb, "{\"schemaVersion\":1,\"state\":\"verified\"}\n", 0o640);

    const recovered = try tx.recoverAll();
    defer {
        for (recovered) |n| a.free(n);
        a.free(recovered);
    }
    try host.assertFile(dp, delivery_b);
    try host.assertFile(host.generation, "3\n");
    const st_b = try host.stateName("d-interrupted-commit");
    defer a.free(st_b);
    try std.testing.expectEqualStrings("committed", st_b);

    host.verify_ok = false;
    const req_c = try testRequest(a, "d-interrupted-rollback");
    req_c.value.object.getPtr("configurationGeneration").?.* = .{ .integer = 3 };
    var out_c = try tx.apply(req_c.value, host.managed, null, host.callbacks());
    out_c.deinit();
    try host.assertFile(host.generation, "3\n");
    const delivery_c = try host.read(dp);
    defer a.free(delivery_c);
    // Crash after rollback bundle was written but before its delivery/state.
    try fs.writeAtomic(dp, delivery_b, 0o640);
    const wc = try host.work("d-interrupted-rollback");
    defer a.free(wc);
    const spc = try std.fmt.allocPrint(a, "{s}/state.json", .{wc});
    defer a.free(spc);
    try fs.writeAtomic(spc, "{\"schemaVersion\":1,\"state\":\"applied\"}\n", 0o640);
    const recovered2 = try tx.recoverAll();
    defer {
        for (recovered2) |n| a.free(n);
        a.free(recovered2);
    }
    try host.assertFile(dp, delivery_c);
    try host.assertFile(host.generation, "3\n");
    const st_c = try host.stateName("d-interrupted-rollback");
    defer a.free(st_c);
    try std.testing.expectEqualStrings("rolledBack", st_c);
}
