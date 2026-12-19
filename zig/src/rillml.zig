//! Verified RillML native-runtime status.
//!
//! The Runtime only *reflects* the installed RillML tree over IPC; it never
//! installs, probes or mutates it. Reporting "active / verified" on the
//! strength of `state.json.currentVersion` alone is not acceptable: the
//! installed binary must match the recorded identity (size + SHA256) and the
//! tree must be free of an interrupted lifecycle transaction. The contract is
//! the Python `RillMLRuntimeManager.status()/native_status()` pair:
//!
//!   available only when: no `.txn-*` pending, state.json is a safe regular
//!   root-owned (for euid 0) non-writable file, the recorded `currentRecord`
//!   matches `current/rill-runtime` byte-for-byte, and that file has an
//!   executable, non-world/group-writable mode.
const std = @import("std");
const util = @import("util.zig");
const fs = @import("fsutil.zig");
const consumer = @import("rillml_consumer.zig");

pub const Allocator = std.mem.Allocator;

/// Root-only manager entrypoint used by the future native CLI. `args[0]` is
/// `status|resolve|install|upgrade|reinstall|rollback` (without the leading
/// `rillml` token). On success the returned Value is the manager `result`, not
/// the CLI envelope. Root enforcement and `rootRequired` are explicit.
pub const dispatchCli = consumer.dispatchCli;
pub const ConsumerError = consumer.Error;
pub const errorCode = consumer.errorCode;
pub const errorReason = consumer.errorReason;
pub const errorMessage = consumer.errorMessage;
pub const verifyIndexBytes = consumer.verifyIndexBytes;
pub const selectRuntimeArtifact = consumer.selectRuntime;
pub const probeRuntime = consumer.probeRuntime;
pub const downloadArtifact = consumer.downloadArtifact;
pub const SUPPORTED_API_VERSION: i64 = 2;

pub const Platform = struct {
    os: []const u8,
    arch: []const u8,
    libc: []const u8,
    supported: bool,
};

/// Host libc, detected from the running root filesystem. The agent itself is a
/// static musl binary, so `builtin.abi` describes the BUILD, not the host: a
/// glibc host must not be reported as musl just because the agent was built
/// against musl.
fn hostLibc() []const u8 {
    if (fs.exists("/lib/ld-musl-x86_64.so.1") or fs.exists("/lib/ld-musl-aarch64.so.1") or fs.exists("/lib/ld-musl-armhf.so.1")) return "musl";
    if (fs.exists("/lib64/ld-linux-x86-64.so.2") or
        fs.exists("/lib/x86_64-linux-gnu/libc.so.6") or
        fs.exists("/lib/aarch64-linux-gnu/libc.so.6") or
        fs.exists("/lib/arm-linux-gnueabihf/libc.so.6")) return "gnu";
    const builtin = @import("builtin");
    return switch (builtin.abi) {
        .musl, .musleabi, .musleabihf => "musl",
        else => "gnu",
    };
}

pub fn detectPlatform() Platform {
    const builtin = @import("builtin");
    const os_name: []const u8 = switch (builtin.os.tag) {
        .linux => "linux",
        else => @tagName(builtin.os.tag),
    };
    const arch: []const u8 = switch (builtin.cpu.arch) {
        .x86_64 => "x86_64",
        .aarch64 => "aarch64",
        .arm => "armv7",
        else => @tagName(builtin.cpu.arch),
    };
    return .{ .os = os_name, .arch = arch, .libc = hostLibc(), .supported = builtin.os.tag == .linux };
}

pub const Inspect = struct {
    supported: bool,
    available: bool,
    reason: ?[]const u8,
    version: ?[]const u8,
    target_os: ?[]const u8,
    target_arch: ?[]const u8,
    target_libc: ?[]const u8,
    api_version: i64,
};

/// Read + verify the installed tree. Every filesystem failure degrades to
/// `unavailable` with an explicit reason; nothing is ever "assumed healthy".
pub fn inspect(alloc: Allocator, root: []const u8) !Inspect {
    const platform = detectPlatform();
    if (!platform.supported) {
        return .{
            .supported = false,
            .available = false,
            .reason = "unsupported-platform",
            .version = null,
            .target_os = platform.os,
            .target_arch = platform.arch,
            .target_libc = platform.libc,
            .api_version = SUPPORTED_API_VERSION,
        };
    }

    // Shared lifecycle lock + ancestor checks (RX-F). The Python manager takes
    // `.lifecycle.lock` (LOCK_EX) for every install/rollback/switch, so taking
    // it shared here guarantees the state.json and the binary we hash belong to
    // the same installed generation instead of a half-switched tree.
    //
    // A failed acquisition is NEVER downgraded to an unlocked read: an
    // installed tree we cannot lock consistently is reported as unavailable.
    // The only tolerated case is a genuinely absent lock on a tree with no
    // installed state (nothing to protect yet).
    const lock_path = try std.fmt.allocPrint(alloc, "{s}/.lifecycle.lock", .{root});
    var lifecycle_lock: ?fs.FileLock = null;
    var lock_failure: ?[]const u8 = null;
    var lock_missing = false;
    if (acquireLifecycleLock(lock_path)) |lock| {
        lifecycle_lock = lock;
    } else |err| switch (err) {
        error.FileNotFound => lock_missing = true,
        error.LockBusy => lock_failure = "recovery-required",
        else => lock_failure = "unavailable",
    }
    defer if (lifecycle_lock) |*l| l.release();
    // Symlinked ancestors would make every later check meaningless: O_NOFOLLOW
    // only constrains the final path component.
    if (!ancestorsAreDirectories(root)) {
        return .{
            .supported = true,
            .available = false,
            .reason = "unsafe-path",
            .version = null,
            .target_os = platform.os,
            .target_arch = platform.arch,
            .target_libc = platform.libc,
            .api_version = SUPPORTED_API_VERSION,
        };
    }
    if (lifecycle_lock) |*lock| {
        // A lock that is not a regular file (directory, FIFO, device) is not
        // the manager's lock: refuse to report a verified install through it.
        const lock_st = fs.fdStat(.{ .fd = lock.fd }) catch null;
        if (lock_st == null or !std.os.linux.S.ISREG(lock_st.?.mode)) lock_failure = "unsafe-path";
    }
    if (lock_missing) {
        // Missing lock + an installed state means the lifecycle lock vanished
        // underneath us; that is not "nothing installed".
        const state_st = fs.statTry(try std.fmt.allocPrint(alloc, "{s}/state.json", .{root})) catch |err| switch (err) {
            error.FileNotFound => null,
            else => return err,
        };
        if (state_st != null) lock_failure = "recovery-required";
    }
    if (lock_failure) |reason| {
        return .{
            .supported = true,
            .available = false,
            .reason = reason,
            .version = null,
            .target_os = platform.os,
            .target_arch = platform.arch,
            .target_libc = platform.libc,
            .api_version = SUPPORTED_API_VERSION,
        };
    }

    const pending = try hasPendingTransaction(alloc, root);
    const state = try readState(alloc, root);
    var out = Inspect{
        .supported = true,
        .available = false,
        .reason = null,
        .version = null,
        .target_os = if (state) |s| util.getStr(s, "targetOs") else null,
        .target_arch = if (state) |s| util.getStr(s, "targetArch") else null,
        .target_libc = if (state) |s| util.getStr(s, "targetLibc") else null,
        .api_version = if (state) |s| (util.getInt(s, "runtimeApiVersion") orelse SUPPORTED_API_VERSION) else SUPPORTED_API_VERSION,
    };
    if (pending) {
        out.reason = "recovery-required";
        return out;
    }
    // An installed generation recorded with an incompatible runtime API is not
    // "unknown": the consumer cannot interpret it and must not report it as
    // available. A missing field keeps the historical/legacy contract.
    if (state) |s| {
        if (util.getInt(s, "runtimeApiVersion")) |api| {
            if (api != SUPPORTED_API_VERSION) {
                out.reason = "api-mismatch";
                return out;
            }
        }
    }
    const version = if (state) |s| util.getStr(s, "version") else null;
    if (version) |v| {
        if (state) |s| {
            // The recorded install identity must describe THIS host. A record
            // for another architecture/libc is not "unknown", it is a
            // mismatch and must not be reported as available.
            if (util.getStr(s, "targetArch")) |a| {
                if (!util.eql(a, platform.arch)) {
                    out.reason = "platform-mismatch";
                    return out;
                }
            }
            if (util.getStr(s, "targetLibc")) |l| {
                if (!util.eql(l, platform.libc)) {
                    out.reason = "platform-mismatch";
                    return out;
                }
            }
            if (util.getStr(s, "targetOs")) |o| {
                if (!util.eql(o, platform.os)) {
                    out.reason = "platform-mismatch";
                    return out;
                }
            }
        }
        if (v.len > 0) {
            const record = if (state) |s| util.get(s, "currentRecord") else null;
            if (record != null and try verifiedFile(alloc, root, "current/rill-runtime", record.?)) {
                out.available = true;
                out.version = v;
                return out;
            }
            out.reason = "unverified-current";
        }
    }
    return out;
}

fn hasPendingTransaction(alloc: Allocator, root: []const u8) !bool {
    const st = fs.statTry(root) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    } orelse return false;
    if (!std.os.linux.S.ISDIR(st.mode)) return false;
    const names = fs.listNamesStrict(alloc, root) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    for (names) |name| {
        if (util.startsWith(name, ".txn-")) return true;
    }
    return false;
}

/// Bounded shared lifecycle lock. A lifecycle writer (install/rollback/switch)
/// may hold LOCK_EX; instead of blocking an IPC worker forever we wait a short,
/// fixed window and then report the tree as recovery-required.
const LOCK_WAIT_TIMEOUT_MS: u64 = 2000;
const LOCK_WAIT_STEP_MS: u64 = 10;

fn acquireLifecycleLock(path: []const u8) !fs.FileLock {
    var waited: u64 = 0;
    while (true) {
        if (try fs.FileLock.tryAcquireShared(path)) |lock| return lock;
        if (waited >= LOCK_WAIT_TIMEOUT_MS) return error.LockBusy;
        util.sleepMillis(LOCK_WAIT_STEP_MS);
        waited += LOCK_WAIT_STEP_MS;
    }
}

/// Every ancestor of `path` must be a real directory (no symlink components).
/// Python's `reject_ancestor_symlinks` applies the same rule to the RillML
/// root; without it a symlinked ancestor can redirect the whole verification.
fn ancestorsAreDirectories(path: []const u8) bool {
    if (path.len == 0) return false;
    var i: usize = 1;
    while (i <= path.len) : (i += 1) {
        if (i != path.len and path[i] != '/') continue;
        const part = path[0..i];
        // A component that does not exist yet cannot be a symlink: a missing
        // RillML root is "nothing installed", not "unsafe path".
        const st = (fs.statTry(part) catch return false) orelse continue;
        if (!std.os.linux.S.ISDIR(st.mode)) return false;
    }
    return true;
}

/// Safe state.json read: a symlinked, non-regular, group/world-writable or
/// (when running as root) foreign-owned state file is treated as absent. The
/// type check and the parse read the SAME descriptor, so the file cannot be
/// swapped between the check and the read.
fn readState(alloc: Allocator, root: []const u8) !?util.Value {
    const state_path = try std.fmt.allocPrint(alloc, "{s}/state.json", .{root});
    const f = fs.openReadNoFollow(state_path) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer f.close();
    const st = fs.fdStat(f) catch return null;
    if (!std.os.linux.S.ISREG(st.mode)) return null;
    if (st.mode & 0o022 != 0) return null;
    if (std.os.linux.geteuid() == 0 and st.uid != 0) return null;
    const data = f.readToEndAlloc(alloc, 4 * 1024 * 1024) catch return null;
    defer alloc.free(data);
    var parsed = util.parse(alloc, data) catch return null;
    defer parsed.deinit();
    if (!util.isObj(parsed.value)) return null;
    return try util.clone(alloc, parsed.value);
}

/// Python `_verified_file`: the recorded identity must describe this exact
/// file, and the file must be a non-writable, executable, regular file.
pub fn verifiedFile(alloc: Allocator, root: []const u8, rel: []const u8, record: util.Value) !bool {
    if (!util.isObj(record)) return false;
    const root_st = (fs.statTry(root) catch return false) orelse return false;
    if (!std.os.linux.S.ISDIR(root_st.mode) or root_st.mode & 0o022 != 0) return false;
    if (std.os.linux.geteuid() == 0 and root_st.uid != 0) return false;
    const path = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ root, rel });
    // The binary's own directory must be a real directory: O_NOFOLLOW on the
    // file does not protect against a symlinked `current` directory.
    const parent = std.fs.path.dirname(path) orelse return false;
    const parent_st = (fs.statTry(parent) catch return false) orelse return false;
    if (!std.os.linux.S.ISDIR(parent_st.mode)) return false;
    // Type, size and digest are all taken from ONE descriptor: a rename or
    // symlink swap cannot present a different file to the hash than to the
    // checks.
    const f = fs.openReadNoFollow(path) catch return false;
    defer f.close();
    const st = fs.fdStat(f) catch return false;
    if (!std.os.linux.S.ISREG(st.mode)) return false;
    if (st.mode & 0o111 == 0) return false;
    if (st.mode & 0o022 != 0) return false;
    const want_size = util.getInt(record, "size") orelse return false;
    if (want_size < 0 or st.size != @as(u64, @intCast(want_size))) return false;
    const want = util.getStr(record, "sha256") orelse return false;
    if (want.len != 64 or !isLowerHex(want)) return false;
    const got = fs.fdSha256(f) catch return false;
    return util.eql(&got, want);
}

fn isLowerHex(s: []const u8) bool {
    for (s) |c| {
        if (!(c >= '0' and c <= '9') and !(c >= 'a' and c <= 'f')) return false;
    }
    return true;
}

const test_fs = fs;

test "rillml status requires a verified binary identity, not just a version field" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = util.TestTmp.init("rillml") catch return error.SkipZigTest;
    defer tmp.deinit();
    const root = try a.dupe(u8, tmp.pathBuf());
    try test_fs.mkdirp(try std.fmt.allocPrint(a, "{s}/current", .{root}));
    const bin_path = try std.fmt.allocPrint(a, "{s}/current/rill-runtime", .{root});
    try test_fs.writeAtomic(bin_path, "#!/bin/true\n", 0o755);
    const digest = try test_fs.fileSha256NoFollow(bin_path);
    const size = try test_fs.fileSize(bin_path);
    const lock_path = try std.fmt.allocPrint(a, "{s}/.lifecycle.lock", .{root});
    try test_fs.writeAtomic(lock_path, "", 0o600);

    // 1. A version without a matching binary record is NOT available.
    var state = util.objAlloc(a);
    try util.putStr(&state, "version", "1.2.3");
    try util.putInt(&state, "runtimeApiVersion", 2);
    try test_fs.writeJson(a, try std.fmt.allocPrint(a, "{s}/state.json", .{root}), state, 0o600);
    var info = try inspect(a, root);
    try std.testing.expect(!info.available);
    try std.testing.expectEqualStrings("unverified-current", info.reason.?);

    // 2. A wrong digest still is NOT available.
    var record = util.objAlloc(a);
    try util.putStr(&record, "sha256", "0000000000000000000000000000000000000000000000000000000000000000");
    try util.putInt(&record, "size", @intCast(size));
    try util.put(&state, "currentRecord", record);
    try test_fs.writeJson(a, try std.fmt.allocPrint(a, "{s}/state.json", .{root}), state, 0o600);
    info = try inspect(a, root);
    try std.testing.expect(!info.available);

    // 3. The exact recorded identity is available and verified.
    record = util.objAlloc(a);
    try util.putStr(&record, "sha256", &digest);
    try util.putInt(&record, "size", @intCast(size));
    try util.put(&state, "currentRecord", record);
    try test_fs.writeJson(a, try std.fmt.allocPrint(a, "{s}/state.json", .{root}), state, 0o600);
    info = try inspect(a, root);
    try std.testing.expect(info.available);
    try std.testing.expectEqualStrings("1.2.3", info.version.?);

    // 4. Any byte change invalidates it.
    try test_fs.writeAtomic(bin_path, "#!/bin/false\n", 0o755);
    info = try inspect(a, root);
    try std.testing.expect(!info.available);

    // 5. A pending lifecycle transaction blocks availability entirely.
    try test_fs.writeAtomic(bin_path, "#!/bin/true\n", 0o755);
    const digest2 = try test_fs.fileSha256NoFollow(bin_path);
    record = util.objAlloc(a);
    try util.putStr(&record, "sha256", &digest2);
    try util.putInt(&record, "size", @intCast(try test_fs.fileSize(bin_path)));
    try util.put(&state, "currentRecord", record);
    try test_fs.writeJson(a, try std.fmt.allocPrint(a, "{s}/state.json", .{root}), state, 0o600);
    try test_fs.mkdirp(try std.fmt.allocPrint(a, "{s}/.txn-interrupted", .{root}));
    info = try inspect(a, root);
    try std.testing.expect(!info.available);
    try std.testing.expectEqualStrings("recovery-required", info.reason.?);
}

test "rillml status never degrades a lock failure to an unlocked verified read" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = util.TestTmp.init("rillml-lock") catch return error.SkipZigTest;
    defer tmp.deinit();
    const root = try a.dupe(u8, tmp.pathBuf());
    try test_fs.mkdirp(try std.fmt.allocPrint(a, "{s}/current", .{root}));
    const bin_path = try std.fmt.allocPrint(a, "{s}/current/rill-runtime", .{root});
    try test_fs.writeAtomic(bin_path, "#!/bin/true\n", 0o755);
    var record = util.objAlloc(a);
    const bin_digest = try test_fs.fileSha256NoFollow(bin_path);
    try util.putStr(&record, "sha256", &bin_digest);
    try util.putInt(&record, "size", @intCast(try test_fs.fileSize(bin_path)));
    var state = util.objAlloc(a);
    try util.putStr(&state, "version", "1.2.3");
    try util.putInt(&state, "runtimeApiVersion", 2);
    try util.put(&state, "currentRecord", record);
    const state_path = try std.fmt.allocPrint(a, "{s}/state.json", .{root});
    try test_fs.writeJson(a, state_path, state, 0o600);
    const lock_path = try std.fmt.allocPrint(a, "{s}/.lifecycle.lock", .{root});

    // A missing lifecycle lock on an INSTALLED tree is not "nothing installed".
    var info = try inspect(a, root);
    try std.testing.expect(!info.available);
    try std.testing.expectEqualStrings("recovery-required", info.reason.?);

    // A lock that is not a regular file cannot vouch for the tree.
    try test_fs.mkdirp(lock_path);
    info = try inspect(a, root);
    try std.testing.expect(!info.available);
    try std.testing.expectEqualStrings("unavailable", info.reason.?);
    try test_fs.removeTree(lock_path);

    // A lifecycle writer holding LOCK_EX must time out, never block forever.
    try test_fs.writeAtomic(lock_path, "", 0o600);
    var writer = try test_fs.FileLock.acquire(lock_path);
    info = try inspect(a, root);
    try std.testing.expect(!info.available);
    try std.testing.expectEqualStrings("recovery-required", info.reason.?);
    writer.release();

    // An incompatible recorded runtime API is a rejection, not a fallback.
    var bad = util.objAlloc(a);
    try util.putStr(&bad, "version", "1.2.3");
    try util.putInt(&bad, "runtimeApiVersion", 99);
    try util.put(&bad, "currentRecord", record);
    try test_fs.writeJson(a, state_path, bad, 0o600);
    info = try inspect(a, root);
    try std.testing.expect(!info.available);
    try std.testing.expectEqualStrings("api-mismatch", info.reason.?);

    // Restoring the supported API version makes it available again: the
    // rejection above is caused by the API value, not by the lock cleanup.
    try test_fs.writeJson(a, state_path, state, 0o600);
    info = try inspect(a, root);
    try std.testing.expect(info.available);
    try std.testing.expectEqualStrings("1.2.3", info.version.?);
}

test "production RillML consumer pins match the audited v1.10.0 contract" {
    try std.testing.expectEqualStrings("rillml-examples-2026-001", consumer.DEFAULT_PUBLISHER_KEY_ID);
    try std.testing.expectEqualStrings("29fd1fc2f22bd7e405aec167ff0a0d8de791f011c415075d4c5f9f64fd93fc2e", consumer.DEFAULT_PUBLIC_KEY_HEX);
    try std.testing.expectEqualStrings("1.10.0", consumer.EXPECTED_RELEASE_VERSION);
    try std.testing.expect(std.mem.endsWith(u8, consumer.STABLE_INDEX_URL, "/v1.10.0/stable-index.json"));
    try std.testing.expectEqual(@as(i64, 2), consumer.SUPPORTED_API_VERSION);
}

test "a world-writable installed binary is never reported as verified" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = util.TestTmp.init("rillml2") catch return error.SkipZigTest;
    defer tmp.deinit();
    const root = try a.dupe(u8, tmp.pathBuf());
    try test_fs.mkdirp(try std.fmt.allocPrint(a, "{s}/current", .{root}));
    const bin_path = try std.fmt.allocPrint(a, "{s}/current/rill-runtime", .{root});
    try test_fs.writeAtomic(bin_path, "#!/bin/true\n", 0o777);
    const digest = try test_fs.fileSha256NoFollow(bin_path);
    var record = util.objAlloc(a);
    try util.putStr(&record, "sha256", &digest);
    try util.putInt(&record, "size", @intCast(try test_fs.fileSize(bin_path)));
    var state = util.objAlloc(a);
    try util.putStr(&state, "version", "9.9.9");
    try util.put(&state, "currentRecord", record);
    try test_fs.writeJson(a, try std.fmt.allocPrint(a, "{s}/state.json", .{root}), state, 0o600);
    const info = try inspect(a, root);
    try std.testing.expect(!info.available);
}
