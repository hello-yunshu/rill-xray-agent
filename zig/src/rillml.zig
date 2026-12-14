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

pub const Allocator = std.mem.Allocator;
pub const SUPPORTED_API_VERSION: i64 = 2;

pub const Platform = struct {
    os: []const u8,
    arch: []const u8,
    libc: []const u8,
    supported: bool,
};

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
    const libc: []const u8 = switch (builtin.abi) {
        .musl, .musleabi, .musleabihf => "musl",
        else => "gnu",
    };
    return .{ .os = os_name, .arch = arch, .libc = libc, .supported = builtin.os.tag == .linux };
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
    const version = if (state) |s| util.getStr(s, "version") else null;
    if (version) |v| {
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

/// Safe state.json read: a symlinked, non-regular, group/world-writable or
/// (when running as root) foreign-owned state file is treated as absent.
fn readState(alloc: Allocator, root: []const u8) !?util.Value {
    const state_path = try std.fmt.allocPrint(alloc, "{s}/state.json", .{root});
    const st = fs.statTry(state_path) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    } orelse return null;
    if (!std.os.linux.S.ISREG(st.mode)) return null;
    if (st.mode & 0o022 != 0) return null;
    if (std.os.linux.geteuid() == 0 and st.uid != 0) return null;
    var parsed = fs.readJsonStrict(alloc, state_path) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer parsed.deinit();
    if (!util.isObj(parsed.value)) return null;
    return try util.clone(alloc, parsed.value);
}

/// Python `_verified_file`: the recorded identity must describe this exact
/// file, and the file must be a non-writable, executable, regular file.
pub fn verifiedFile(alloc: Allocator, root: []const u8, rel: []const u8, record: util.Value) !bool {
    if (!util.isObj(record)) return false;
    const root_st = (fs.statTry(root) catch return false) orelse return false;
    if (std.os.linux.S.ISLNK(root_st.mode)) return false;
    const path = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ root, rel });
    const st = (fs.statTry(path) catch return false) orelse return false;
    if (std.os.linux.S.ISLNK(st.mode) or !std.os.linux.S.ISREG(st.mode)) return false;
    if (st.mode & 0o111 == 0) return false;
    if (st.mode & 0o022 != 0) return false;
    const want_size = util.getInt(record, "size") orelse return false;
    if (want_size < 0 or st.size != @as(u64, @intCast(want_size))) return false;
    const want = util.getStr(record, "sha256") orelse return false;
    if (want.len != 64 or !isLowerHex(want)) return false;
    const got = fs.fileSha256NoFollow(path) catch return false;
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
