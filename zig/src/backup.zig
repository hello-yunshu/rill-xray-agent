//! Bounded, privacy-filtered state backups.
//!
//! This is the FZ-03 state archive format used independently of the root-apply
//! managed-file transaction.  It is byte-compatible with the Python reference
//! manifest (canonical JSON + '\n') and reads ordinary stored ZIP archives.
//!
//! Security properties:
//!   * every member has explicit count/size/ratio limits before allocation;
//!   * paths are normalized like PurePosixPath, reject traversal and must be
//!     unique, and state entries live below data/ with at least three parts;
//!   * only UTF-8 JSON without secret keys/markers is selected or restored;
//!   * source trees and restore targets are anchored with O_NOFOLLOW directory
//!     descriptors, so a symlink inside an existing target is moved aside and
//!     removed as a link rather than followed;
//!   * output publication and restore transitions are atomic and durable, with
//!     a canonical recovery journal before either target rename.

const std = @import("std");
const util = @import("util.zig");
const fsutil = @import("fsutil.zig");

const linux = std.os.linux;
const AT = linux.AT;

pub const MAX_ENTRIES: usize = 4096;
pub const MAX_MEMBER: u64 = 16 * 1024 * 1024;
pub const MAX_MANIFEST: u64 = 1024 * 1024;
pub const MAX_TOTAL: u64 = 256 * 1024 * 1024;
pub const MAX_RATIO: u64 = 200;
pub const MAX_NAME: usize = 4096;
pub const MAX_JOURNAL: usize = 1024 * 1024;

const MANIFEST_NAME = "MANIFEST.json";
const FIXED_DOS_DATE: u16 = ((2026 - 1980) << 9) | (8 << 5) | 4;
const FIXED_DOS_TIME: u16 = 0;

const central_file_header = 0x02014b50;
const local_file_header = 0x04034b50;
const end_central_header = 0x06054b50;

pub const Source = struct {
    label: []const u8,
    root: []const u8,
};

const PathError = error{
    UnsafePath,
    SymlinkRejected,
    InvalidName,
};

fn zBytes(name: []const u8, buf: *[4096]u8) ![:0]const u8 {
    if (name.len == 0 or name.len + 1 > buf.len) return error.InvalidName;
    @memcpy(buf[0..name.len], name);
    buf[name.len] = 0;
    return buf[0..name.len :0];
}

fn openAt(dirfd: linux.fd_t, name: []const u8, flags: linux.O, mode: u32) !fsutil.Fd {
    var buf: [4096]u8 = undefined;
    const z = try zBytes(name, &buf);
    const rc = linux.openat(dirfd, z, flags, mode);
    switch (linux.errno(rc)) {
        .SUCCESS => return .{ .fd = @intCast(rc) },
        .NOENT => return error.FileNotFound,
        .LOOP => return error.SymlinkRejected,
        .NOTDIR => return error.NotDir,
        .EXIST => return error.AlreadyExists,
        .ACCES, .PERM => return error.AccessDenied,
        .NAMETOOLONG => return error.InvalidName,
        .INTR => return error.Interrupted,
        else => return error.IoFailure,
    }
}

fn openDirectoryAt(dirfd: linux.fd_t, name: []const u8) !fsutil.Fd {
    return openAt(dirfd, name, .{
        .ACCMODE = .RDONLY,
        .DIRECTORY = true,
        .NOFOLLOW = true,
        .CLOEXEC = true,
    }, 0);
}

fn openFileAt(dirfd: linux.fd_t, name: []const u8, writable: bool, should_create: bool, exclusive: bool, mode: u32) !fsutil.Fd {
    return openAt(dirfd, name, .{
        .ACCMODE = if (writable) .WRONLY else .RDONLY,
        .CREAT = should_create,
        .EXCL = exclusive,
        .NOFOLLOW = true,
        .CLOEXEC = true,
    }, mode);
}

const AtStat = struct {
    mode: u16,
    size: u64,
};

fn statAt(dirfd: linux.fd_t, name: []const u8, nofollow: bool) !?AtStat {
    var buf: [4096]u8 = undefined;
    const z = try zBytes(name, &buf);
    var st: linux.Statx = std.mem.zeroes(linux.Statx);
    const mask: linux.STATX = @bitCast(@as(u32, 0x7ff));
    const rc = linux.statx(dirfd, z, if (nofollow) AT.SYMLINK_NOFOLLOW else 0, mask, &st);
    switch (linux.errno(rc)) {
        .SUCCESS => return .{ .mode = st.mode, .size = st.size },
        .NOENT => return null,
        .LOOP => return error.SymlinkRejected,
        .NOTDIR => return error.NotDir,
        .ACCES, .PERM => return error.AccessDenied,
        .NAMETOOLONG => return error.InvalidName,
        else => return error.IoFailure,
    }
}

fn mkdirAt(dirfd: linux.fd_t, name: []const u8, mode: u32) !void {
    var buf: [4096]u8 = undefined;
    const z = try zBytes(name, &buf);
    const rc = linux.mkdirat(dirfd, z, mode);
    switch (linux.errno(rc)) {
        .SUCCESS => return,
        .EXIST => return error.AlreadyExists,
        .NOENT => return error.FileNotFound,
        .ACCES, .PERM => return error.AccessDenied,
        .NAMETOOLONG => return error.InvalidName,
        else => return error.IoFailure,
    }
}

fn renameAt(oldfd: linux.fd_t, old: []const u8, newfd: linux.fd_t, new: []const u8) !void {
    var ob: [4096]u8 = undefined;
    var nb: [4096]u8 = undefined;
    const oz = try zBytes(old, &ob);
    const nz = try zBytes(new, &nb);
    switch (linux.errno(linux.renameat(oldfd, oz, newfd, nz))) {
        .SUCCESS => return,
        .NOENT => return error.FileNotFound,
        .EXIST, .NOTEMPTY => return error.AlreadyExists,
        .LOOP => return error.SymlinkRejected,
        .ACCES, .PERM => return error.AccessDenied,
        else => return error.IoFailure,
    }
}

fn linkAt(oldfd: linux.fd_t, old: []const u8, newfd: linux.fd_t, new: []const u8) !void {
    var ob: [4096]u8 = undefined;
    var nb: [4096]u8 = undefined;
    const oz = try zBytes(old, &ob);
    const nz = try zBytes(new, &nb);
    switch (linux.errno(linux.linkat(oldfd, oz, newfd, nz, 0))) {
        .SUCCESS => return,
        .EXIST => return error.AlreadyExists,
        .NOENT => return error.FileNotFound,
        .LOOP => return error.SymlinkRejected,
        .ACCES, .PERM => return error.AccessDenied,
        else => return error.IoFailure,
    }
}

fn unlinkAt(dirfd: linux.fd_t, name: []const u8, directory: bool) !void {
    var buf: [4096]u8 = undefined;
    const z = try zBytes(name, &buf);
    const rc = linux.unlinkat(dirfd, z, if (directory) AT.REMOVEDIR else 0);
    switch (linux.errno(rc)) {
        .SUCCESS, .NOENT => return,
        .NOTEMPTY, .EXIST => return error.DirectoryNotEmpty,
        .ACCES, .PERM => return error.AccessDenied,
        else => return error.IoFailure,
    }
}

fn fsyncFd(fd: linux.fd_t) !void {
    const f = fsutil.Fd{ .fd = fd };
    try f.sync();
}

fn randomToken(comptime bytes: usize) [bytes * 2]u8 {
    var raw: [bytes]u8 = undefined;
    util.randomBytes(&raw);
    return std.fmt.bytesToHex(raw, .lower);
}

fn currentDirAlloc(alloc: std.mem.Allocator) ![]u8 {
    var buf: [4096]u8 = undefined;
    const rc = linux.getcwd(&buf, buf.len);
    switch (linux.errno(rc)) {
        .SUCCESS => return alloc.dupe(u8, buf[0..rc]),
        else => return error.IoFailure,
    }
}

/// Build a lexical absolute path while checking every raw normal component
/// before a following '..' can hide it.  Existing symlinks are rejected.  The
/// returned path has no '.' or '..' components; subsequent operations still
/// use O_NOFOLLOW directory opens to close replacement races.
fn secureAbsolute(alloc: std.mem.Allocator, input: []const u8) ![]u8 {
    if (input.len == 0 or std.mem.indexOfScalar(u8, input, 0) != null) return error.UnsafePath;
    const absolute = if (input[0] == '/') try alloc.dupe(u8, input) else blk: {
        const cwd = try currentDirAlloc(alloc);
        defer alloc.free(cwd);
        break :blk try std.fs.path.join(alloc, &.{ cwd, input });
    };
    defer alloc.free(absolute);

    var normalized = std.array_list.Managed(u8).init(alloc);
    errdefer normalized.deinit();
    try normalized.append('/');
    var raw_prefix = std.array_list.Managed(u8).init(alloc);
    defer raw_prefix.deinit();
    try raw_prefix.append('/');

    // Inspect the UNNORMALIZED prefix.  In /tmp/link/../state, checking only
    // /tmp/state after lexical '..' removal would miss the traversed link.
    // The dirfd opens below still use O_NOFOLLOW against replacement races.
    var it = std.mem.splitScalar(u8, absolute, '/');
    while (it.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".")) continue;
        // Resolving '..' lexically and then opening a different path can diverge
        // from kernel traversal if an ancestor is replaced by a symlink.  Reject
        // it for host backup roots/outputs/targets rather than normalizing away
        // that distinction.  Archive member paths reject '..' independently.
        if (std.mem.eql(u8, part, "..")) return error.UnsafePath;
        if (raw_prefix.items.len > 1) try raw_prefix.append('/');
        try raw_prefix.appendSlice(part);
        const st = fsutil.statTry(raw_prefix.items) catch |err| switch (err) {
            error.FileNotFound => null,
            else => return err,
        };
        if (st) |info| {
            if (linux.S.ISLNK(info.mode)) return error.SymlinkRejected;
        }
        if (normalized.items.len != 1) try normalized.append('/');
        try normalized.appendSlice(part);
    }
    if (normalized.items.len == 1) return normalized.toOwnedSlice();
    return normalized.toOwnedSlice();
}

fn parentAndName(path: []const u8) struct { parent: []const u8, name: []const u8 } {
    const parent = std.fs.path.dirname(path) orelse "/";
    const name = std.fs.path.basename(path);
    return .{ .parent = if (parent.len == 0) "/" else parent, .name = name };
}

fn openSecureDirPath(alloc: std.mem.Allocator, path: []const u8) !fsutil.Fd {
    _ = alloc;
    var fd: linux.fd_t = @intCast(linux.open("/", .{
        .ACCMODE = .RDONLY,
        .DIRECTORY = true,
        .CLOEXEC = true,
    }, 0));
    var it = std.mem.splitScalar(u8, path, '/');
    while (it.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".")) continue;
        const next = try openDirectoryAt(fd, part);
        _ = linux.close(fd);
        fd = next.fd;
    }
    return .{ .fd = fd };
}

fn createSecureDirs(alloc: std.mem.Allocator, path: []const u8) !fsutil.Fd {
    _ = alloc;
    var fd: linux.fd_t = @intCast(linux.open("/", .{
        .ACCMODE = .RDONLY,
        .DIRECTORY = true,
        .CLOEXEC = true,
    }, 0));
    var it = std.mem.splitScalar(u8, path, '/');
    while (it.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".")) continue;
        const opened = openDirectoryAt(fd, part) catch |err| switch (err) {
            error.FileNotFound => blk: {
                try mkdirAt(fd, part, 0o777);
                break :blk try openDirectoryAt(fd, part);
            },
            else => return err,
        };
        _ = linux.close(fd);
        fd = opened.fd;
    }
    return .{ .fd = fd };
}

// --------------------------------------------------------------- path/JSON

/// PurePosixPath-compatible normalization for the components relevant here.
/// Empty and '.' components disappear, '..' is forbidden, and the result is a
/// '/' joined relative path.  The allocator owns the returned bytes.
fn safeRelative(alloc: std.mem.Allocator, name: []const u8) ![]u8 {
    if (name.len == 0 or name.len > MAX_NAME or std.mem.indexOfScalar(u8, name, 0) != null)
        return error.UnsafePath;
    if (name[0] == '/') return error.UnsafePath;
    if (std.mem.startsWith(u8, name, "//")) return error.UnsafePath;

    var out = std.array_list.Managed(u8).init(alloc);
    errdefer out.deinit();
    var parts: usize = 0;
    var it = std.mem.splitScalar(u8, name, '/');
    while (it.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".")) continue;
        if (std.mem.eql(u8, part, "..")) return error.UnsafePath;
        if (parts != 0) try out.append('/');
        try out.appendSlice(part);
        parts += 1;
    }
    if (parts == 0) return error.UnsafePath;
    return out.toOwnedSlice();
}

fn pathHasDataPrefix(normalized: []const u8) bool {
    return std.mem.startsWith(u8, normalized, "data/") and normalized.len > 5;
}

fn countParts(name: []const u8) usize {
    var count: usize = 1;
    for (name) |c| if (c == '/') {
        count += 1;
    };
    return count;
}

const DENY_NAMES = [_][]const u8{
    "private", "secret", "token", "password", "credential", "xray.key", "id_rsa", "id_ed25519",
};

fn asciiLower(c: u8) u8 {
    return if (c >= 'A' and c <= 'Z') c + 32 else c;
}

fn deniedPart(part: []const u8) bool {
    var lowered: [512]u8 = undefined;
    var n: usize = 0;
    var offset: usize = 0;
    while (offset < part.len) {
        const piece = nextLowered(part, &offset) catch return true;
        if (n + piece.len > lowered.len) return true;
        @memcpy(lowered[n .. n + piece.len], piece.bytes[0..piece.len]);
        n += piece.len;
    }
    for (DENY_NAMES) |bad| {
        if (std.mem.eql(u8, lowered[0..n], bad)) return true;
    }
    // Intentional native hardening beyond Python's exact-component check:
    // token.json, private.key and id_rsa.pub carry the same sensitive stem.
    // Strip repeatedly so token.json.backup cannot hide behind an outer suffix.
    // This applies to CREATION only; verify/restore uses the legacy-compatible
    // content scan (see safeContentVerified).
    var end = n;
    while (std.mem.lastIndexOfScalar(u8, lowered[0..end], '.')) |dot| {
        if (dot == 0) break;
        for (DENY_NAMES) |bad| {
            if (std.mem.eql(u8, lowered[0..dot], bad)) return true;
        }
        if (dot == end) break;
        end = dot;
    }
    return false;
}

fn deniedPath(name: []const u8) bool {
    var it = std.mem.splitScalar(u8, name, '/');
    while (it.next()) |part| if (deniedPart(part)) return true;
    return false;
}

const SECRET_KEYS = [_][]const u8{
    "privatekey",    "token",      "accesstoken", "refreshtoken", "password",
    "authorization", "credential", "secret",      "clientsecret", "apikey",
};

/// Python str.lower() can expand one code point to multiple UTF-8 bytes.
/// Among all Unicode code points in the current standard, only U+0130 expands
/// to ASCII ("i" + combining dot) and U+212A folds to an ASCII letter.  All
/// other non-ASCII lowercasing cannot create the ASCII secret markers, so the
/// original UTF-8 bytes are retained for those code points.
const Lowered = struct { bytes: [4]u8, len: usize };

fn lowerCodePoint(cp: u21, original: []const u8) Lowered {
    if (cp < 0x80) return .{ .bytes = .{ asciiLower(@intCast(cp)), 0, 0, 0 }, .len = 1 };
    if (cp == 0x212A) return .{ .bytes = .{ 'k', 0, 0, 0 }, .len = 1 };
    if (cp == 0x0130) return .{ .bytes = .{ 'i', 0xCC, 0x87, 0 }, .len = 3 };
    var out: [4]u8 = .{ 0, 0, 0, 0 };
    @memcpy(out[0..original.len], original);
    return .{ .bytes = out, .len = original.len };
}

fn nextLowered(text: []const u8, offset: *usize) !Lowered {
    const len = std.unicode.utf8ByteSequenceLength(text[offset.*]) catch return error.InvalidJson;
    if (offset.* + len > text.len) return error.InvalidJson;
    const original = text[offset.* .. offset.* + len];
    const cp = std.unicode.utf8Decode(original) catch return error.InvalidJson;
    offset.* += len;
    return lowerCodePoint(cp, original);
}

fn secretKey(key: []const u8) bool {
    var normalized: [256]u8 = undefined;
    var n: usize = 0;
    var offset: usize = 0;
    while (offset < key.len) {
        const part = nextLowered(key, &offset) catch return true;
        for (part.bytes[0..part.len]) |c| {
            if (c == '-' or c == '_') continue;
            if (n == normalized.len) return true;
            normalized[n] = c;
            n += 1;
        }
    }
    for (SECRET_KEYS) |bad| {
        if (std.mem.eql(u8, normalized[0..n], bad)) return true;
    }
    return false;
}

const SECRET_MARKERS = [_][]const u8{
    "vless://",   "vmess://",    "trojan://",   "ss://",
    "privatekey", "private_key", "private key", "authorization:",
    "bearer ",    "github_pat_", "ghp_",        "-----begin",
};

fn containsSecretMarker(alloc: std.mem.Allocator, text: []const u8) !bool {
    var lowered = std.array_list.Managed(u8).init(alloc);
    defer lowered.deinit();
    try lowered.ensureTotalCapacity(text.len + 4);
    var offset: usize = 0;
    while (offset < text.len) {
        const part = nextLowered(text, &offset) catch return true;
        try lowered.appendSlice(part.bytes[0..part.len]);
    }
    for (SECRET_MARKERS) |needle| {
        if (std.mem.indexOf(u8, lowered.items, needle) != null) return true;
    }
    return false;
}

fn hasSecret(alloc: std.mem.Allocator, value: std.json.Value, depth: usize) !bool {
    if (depth > 256) return true;
    switch (value) {
        .object => |map| {
            var it = map.iterator();
            while (it.next()) |entry| {
                if (secretKey(entry.key_ptr.*) or try hasSecret(alloc, entry.value_ptr.*, depth + 1)) return true;
            }
            return false;
        },
        .array => |items| {
            for (items.items) |child| if (try hasSecret(alloc, child, depth + 1)) return true;
            return false;
        },
        .string => |text| return containsSecretMarker(alloc, text),
        else => return false,
    }
}

fn parseJson(alloc: std.mem.Allocator, data: []const u8) !std.json.Value {
    if (!std.unicode.utf8ValidateSlice(data)) return error.InvalidJson;
    return std.json.parseFromSliceLeaky(std.json.Value, alloc, data, .{
        .allocate = .alloc_always,
        .duplicate_field_behavior = .@"error",
    }) catch return error.InvalidJson;
}

/// Python safe_content: denied path components and secret-bearing JSON are
/// excluded.  Duplicate object keys are also rejected rather than allowing a
/// later safe value to hide an earlier secret key.
pub fn safeContent(alloc: std.mem.Allocator, path: []const u8, data: []const u8) !bool {
    return safeContentMode(alloc, path, data, true);
}

/// Creation applies the hardened deny-name filter. Verification/restore must
/// remain able to read legacy Python archives: those already passed the
/// original exact-component deny list at creation time. The recursive secret
/// scan, UTF-8/JSON requirement, duplicate-key rejection and archive manifest
/// checks remain mandatory for every member on verify/restore.
fn safeContentVerified(alloc: std.mem.Allocator, path: []const u8, data: []const u8) !bool {
    return safeContentMode(alloc, path, data, false);
}

fn safeContentMode(alloc: std.mem.Allocator, path: []const u8, data: []const u8, deny_names: bool) !bool {
    const normalized_path = safeRelative(alloc, path) catch return false;
    defer alloc.free(normalized_path);
    if (deny_names and deniedPath(normalized_path)) return false;
    if (!std.unicode.utf8ValidateSlice(data)) return false;
    var parsed = std.json.parseFromSlice(std.json.Value, alloc, data, .{
        .allocate = .alloc_always,
        .duplicate_field_behavior = .@"error",
    }) catch return false;
    defer parsed.deinit();
    return !(try hasSecret(alloc, parsed.value, 0));
}

fn isInt(value: std.json.Value) ?i64 {
    return switch (value) {
        .integer => |v| v,
        else => null,
    };
}

fn valueStr(value: std.json.Value, key: []const u8) ?[]const u8 {
    return switch (value) {
        .object => |o| switch (o.get(key) orelse return null) {
            .string => |s| s,
            else => null,
        },
        else => null,
    };
}

fn valueInt(value: std.json.Value, key: []const u8) ?i64 {
    return switch (value) {
        .object => |o| isInt(o.get(key) orelse return null),
        else => null,
    };
}

fn validDigest(s: []const u8) bool {
    if (s.len != 64) return false;
    for (s) |c| if (!((c >= '0' and c <= '9') or (c >= 'a' and c <= 'f'))) return false;
    return true;
}

fn validateManifest(alloc: std.mem.Allocator, manifest: std.json.Value) !void {
    if (manifest != .object) return error.ManifestInvalid;
    if (valueInt(manifest, "schemaVersion") != 2) return error.UnsupportedSchema;
    const kind = valueStr(manifest, "kind") orelse return error.UnsupportedSchema;
    if (!std.mem.eql(u8, kind, "state")) return error.UnsupportedSchema;
    const platform = valueStr(manifest, "platform") orelse return error.ManifestInvalid;
    if (platform.len == 0) return error.ManifestInvalid;
    switch (manifest.object.get("createdAtEpochSeconds") orelse return error.ManifestInvalid) {
        .integer => |v| if (v < 0) return error.ManifestInvalid,
        .number_string => |s| _ = std.fmt.parseInt(u64, s, 10) catch return error.ManifestInvalid,
        else => return error.ManifestInvalid,
    }
    _ = valueStr(manifest, "candidateVersion") orelse return error.ManifestInvalid;

    const entries_value = switch (manifest.object.get("entries") orelse return error.ManifestInvalid) {
        .array => |a| a,
        else => return error.ManifestInvalid,
    };
    if (entries_value.items.len > MAX_ENTRIES) return error.TooManyEntries;

    var seen_raw = std.StringHashMap(void).init(alloc);
    defer seen_raw.deinit();
    var seen_normalized = std.StringHashMap(void).init(alloc);
    defer seen_normalized.deinit();

    for (entries_value.items) |entry| {
        if (entry != .object) return error.ManifestInvalid;
        const raw_path = valueStr(entry, "path") orelse return error.InvalidEntryPath;
        if (seen_raw.contains(raw_path)) return error.DuplicateMember;
        try seen_raw.put(raw_path, {});
        const normalized = safeRelative(alloc, raw_path) catch return error.InvalidEntryPath;
        if (seen_normalized.contains(normalized)) return error.DuplicateMember;
        try seen_normalized.put(normalized, {});
        if (!pathHasDataPrefix(normalized) or countParts(normalized) < 3)
            return error.InvalidEntryPath;

        const size = valueInt(entry, "size") orelse return error.EntrySizeInvalid;
        if (size < 0 or size > MAX_MEMBER) return error.EntrySizeInvalid;
        const digest = valueStr(entry, "sha256") orelse return error.EntryDigestInvalid;
        if (!validDigest(digest)) return error.EntryDigestInvalid;
        const mode = valueInt(entry, "mode") orelse return error.EntryModeInvalid;
        if (mode < 0 or mode > 0o777) return error.EntryModeInvalid;
    }
    if (try hasSecret(alloc, manifest, 0)) return error.ManifestSecret;
}

// --------------------------------------------------------------------- ZIP

const Member = struct {
    name: []u8,
    normalized: []u8,
    method: u16,
    flags: u16,
    crc: u32,
    compressed_size: u64,
    file_size: u64,
    mode: u32,
    local_offset: u64,
    data_offset: u64 = 0,
};

const Archive = struct {
    alloc: std.mem.Allocator,
    fd: fsutil.Fd,
    size: u64,
    central_offset: u64,
    members: []Member,

    fn close(self: *Archive) void {
        self.fd.close();
    }

    fn find(self: *const Archive, name: []const u8) ?usize {
        for (self.members, 0..) |m, i| if (std.mem.eql(u8, m.name, name)) return i;
        return null;
    }

    fn readMember(self: *const Archive, alloc: std.mem.Allocator, index: usize) !struct { data: []u8, sha256: [64]u8 } {
        const m = self.members[index];
        const size = std.math.cast(usize, m.file_size) orelse return error.MemberTooLarge;
        const data = try alloc.alloc(u8, size);
        errdefer alloc.free(data);
        try preadExact(self.fd, m.data_offset, data);

        var hasher = std.crypto.hash.sha2.Sha256.init(.{});
        hasher.update(data);
        var digest: [32]u8 = undefined;
        hasher.final(&digest);
        const hex = std.fmt.bytesToHex(digest, .lower);

        var crc = std.hash.Crc32.init();
        crc.update(data);
        if (crc.final() != m.crc) return error.MemberCrcMismatch;
        return .{ .data = data, .sha256 = hex };
    }
};

fn preadExact(fd: fsutil.Fd, offset: u64, out: []u8) !void {
    var done: usize = 0;
    var position = offset;
    while (done < out.len) {
        const wanted = @min(out.len - done, 64 * 1024);
        const signed_offset: i64 = std.math.cast(i64, position) orelse return error.InvalidArchive;
        const rc = linux.pread(fd.fd, out.ptr + done, wanted, signed_offset);
        switch (linux.errno(rc)) {
            .SUCCESS => {
                if (rc == 0) return error.TruncatedArchive;
                const n: usize = @intCast(rc);
                done += n;
                position += n;
            },
            .INTR => continue,
            else => return error.IoFailure,
        }
    }
}

fn readU16(raw: []const u8) u16 {
    return std.mem.readInt(u16, raw[0..2], .little);
}

fn readU32(raw: []const u8) u32 {
    return std.mem.readInt(u32, raw[0..4], .little);
}

fn archiveOpen(alloc: std.mem.Allocator, path: []const u8) !Archive {
    const absolute = try secureAbsolute(alloc, path);
    const pc = parentAndName(absolute);
    if (pc.name.len == 0) return error.UnsafePath;
    const parent = try openSecureDirPath(alloc, pc.parent);
    defer parent.close();
    const fd = try openFileAt(parent.fd, pc.name, false, false, false, 0);
    const st = try fsutil.fdStat(fd);
    if (!linux.S.ISREG(st.mode)) {
        fd.close();
        return error.NotRegular;
    }
    const size = try fd.size();
    if (size < 22 or size > std.math.maxInt(i64)) {
        fd.close();
        return error.InvalidArchive;
    }

    const tail_cap = 22 + 65535;
    const read_start = if (size > tail_cap) size - tail_cap else 0;
    const tail_len = std.math.cast(usize, size - read_start) orelse return error.InvalidArchive;
    var tail: [tail_cap]u8 = undefined;
    try preadExact(fd, read_start, tail[0..tail_len]);

    var eocd: ?usize = null;
    var i: usize = tail_len - 22 + 1;
    while (i > 0) {
        i -= 1;
        if (tail_len - i < 22) break;
        if (readU32(tail[i..][0..4]) != end_central_header) continue;
        const comment_len = readU16(tail[i + 20 ..][0..2]);
        const absolute_eocd = read_start + i;
        if (absolute_eocd + 22 + comment_len == size) {
            eocd = i;
            break;
        }
    }
    const e = eocd orelse return error.InvalidArchive;
    const disk = readU16(tail[e + 4 ..][0..2]);
    const cd_disk = readU16(tail[e + 6 ..][0..2]);
    const entries_disk = readU16(tail[e + 8 ..][0..2]);
    const entries = readU16(tail[e + 10 ..][0..2]);
    const cd_size = readU32(tail[e + 12 ..][0..4]);
    const cd_offset = readU32(tail[e + 16 ..][0..4]);
    if (disk != 0 or cd_disk != 0 or entries_disk != entries or entries > MAX_ENTRIES + 1)
        return error.MembersInvalid;
    if (entries == 0) return error.MembersInvalid;
    if (entries == 0xffff or cd_size == 0xffffffff or cd_offset == 0xffffffff)
        return error.UnsupportedZip64;

    const eocd_offset = read_start + e;
    const cd_start: u64 = cd_offset;
    const cd_end = cd_start + cd_size;
    if (cd_end > eocd_offset or cd_end < cd_start) return error.InvalidArchive;

    var members = try std.array_list.Managed(Member).initCapacity(alloc, entries);
    errdefer members.deinit();
    var raw_seen = std.StringHashMap(void).init(alloc);
    defer raw_seen.deinit();
    var normalized_seen = std.StringHashMap(void).init(alloc);
    defer normalized_seen.deinit();

    var cursor: u64 = 0;
    var total: u64 = 0;
    var manifest_found = false;
    var n: usize = 0;
    while (n < entries) : (n += 1) {
        if (cd_size - cursor < 46) return error.InvalidArchive;
        var header: [46]u8 = undefined;
        try preadExact(fd, cd_start + cursor, &header);
        if (readU32(header[0..4]) != central_file_header) return error.InvalidArchive;
        const flags = readU16(header[8..10]);
        const method = readU16(header[10..12]);
        const crc = readU32(header[16..20]);
        const compressed_size = readU32(header[20..24]);
        const file_size = readU32(header[24..28]);
        const name_len = readU16(header[28..30]);
        const extra_len = readU16(header[30..32]);
        const comment_len = readU16(header[32..34]);
        const external_attr = readU32(header[38..42]);
        const local_offset = readU32(header[42..46]);
        cursor += 46;
        if (cursor + name_len + extra_len + comment_len > cd_size) return error.InvalidArchive;
        if (name_len == 0 or name_len > MAX_NAME) return error.MemberPathInvalid;

        const name = try alloc.alloc(u8, name_len);
        try preadExact(fd, cd_start + cursor, name);
        cursor += name_len + extra_len + comment_len;
        if (!std.unicode.utf8ValidateSlice(name) or std.mem.indexOfScalar(u8, name, 0) != null)
            return error.MemberPathInvalid;
        if (raw_seen.contains(name)) return error.DuplicateMember;
        try raw_seen.put(name, {});
        const normalized = try safeRelative(alloc, name);
        if (normalized_seen.contains(normalized)) return error.DuplicateMember;
        try normalized_seen.put(normalized, {});

        if (flags & 1 != 0 or flags & 0x40 != 0) return error.EncryptedUnsupported;
        const limit: u64 = if (std.mem.eql(u8, name, MANIFEST_NAME)) MAX_MANIFEST else MAX_MEMBER;
        if (file_size > limit) return error.MemberTooLarge;
        if (compressed_size != 0 and file_size > MAX_RATIO * compressed_size)
            return error.MemberRatioExceeded;
        if (method != 0) return error.CompressionUnsupported;
        const mode = memberMode(external_attr) catch return error.MemberModeInvalid;
        if (compressed_size != file_size) return error.MemberSizeMismatch;
        total += file_size;
        if (total > MAX_TOTAL) return error.ArchiveTotalTooLarge;
        if (std.mem.eql(u8, name, MANIFEST_NAME)) manifest_found = true;

        var local: [30]u8 = undefined;
        try preadExact(fd, local_offset, &local);
        if (readU32(local[0..4]) != local_file_header) return error.InvalidArchive;
        const local_flags = readU16(local[6..8]);
        const local_method = readU16(local[8..10]);
        const local_name_len = readU16(local[26..28]);
        const local_extra_len = readU16(local[28..30]);
        if (local_flags != flags or local_method != method) return error.InvalidArchive;
        if (flags & 8 == 0) {
            if (readU32(local[14..18]) != crc or
                readU32(local[18..22]) != compressed_size or
                readU32(local[22..26]) != file_size)
            {
                return error.InvalidArchive;
            }
        }
        if (local_name_len != name.len) return error.InvalidArchive;
        var local_name: [MAX_NAME]u8 = undefined;
        try preadExact(fd, local_offset + 30, local_name[0..name.len]);
        if (!std.mem.eql(u8, local_name[0..name.len], name)) return error.InvalidArchive;
        const data_offset = @as(u64, local_offset) + 30 + local_name_len + local_extra_len;
        if (data_offset + compressed_size > cd_start or data_offset + compressed_size < data_offset)
            return error.InvalidArchive;

        try members.append(.{
            .name = name,
            .normalized = normalized,
            .method = method,
            .flags = flags,
            .crc = crc,
            .compressed_size = compressed_size,
            .file_size = file_size,
            .mode = mode,
            .local_offset = local_offset,
            .data_offset = data_offset,
        });
    }
    if (cursor != cd_size) return error.InvalidArchive;
    if (!manifest_found) return error.ManifestMissing;

    return .{
        .alloc = alloc,
        .fd = fd,
        .size = size,
        .central_offset = cd_start,
        .members = try members.toOwnedSlice(),
    };
}

fn memberMode(external_attr: u32) !u32 {
    const shifted: u32 = external_attr >> 16;
    const kind = shifted & linux.S.IFMT;
    if (kind != 0 and kind != linux.S.IFREG) return error.MemberModeInvalid;
    if (shifted & 0o7000 != 0) return error.MemberModeInvalid;
    return shifted & 0o777;
}

fn verifyArchive(alloc: std.mem.Allocator, archive: *Archive) !std.json.Value {
    const manifest_index = archive.find(MANIFEST_NAME) orelse return error.ManifestMissing;
    if (archive.members[manifest_index].file_size > MAX_MANIFEST) return error.MemberTooLarge;
    const manifest = blk: {
        const manifest_bytes = try archive.readMember(alloc, manifest_index);
        defer alloc.free(manifest_bytes.data);
        if (manifest_bytes.data.len != archive.members[manifest_index].file_size)
            return error.ManifestSizeMismatch;
        break :blk try parseJson(alloc, manifest_bytes.data);
    };
    try validateManifest(alloc, manifest);

    const entries = manifest.object.get("entries").?.array;
    if (archive.members.len != entries.items.len + 1) return error.CoverageMismatch;
    for (entries.items) |entry| {
        const path = valueStr(entry, "path").?;
        const index = archive.find(path) orelse return error.CoverageMismatch;
        const member = archive.members[index];
        if (member.file_size != @as(u64, @intCast(valueInt(entry, "size").?)))
            return error.MemberMetadataMismatch;
        if (member.mode != @as(u32, @intCast(valueInt(entry, "mode").?)))
            return error.MemberMetadataMismatch;
        {
            var scratch = std.heap.ArenaAllocator.init(alloc);
            defer scratch.deinit();
            const member_alloc = scratch.allocator();
            const content = try archive.readMember(member_alloc, index);
            if (!std.mem.eql(u8, &content.sha256, valueStr(entry, "sha256").?))
                return error.MemberDigestMismatch;
            if (!try safeContentVerified(member_alloc, path, content.data)) return error.MemberUnsafeContent;
        }
    }
    return manifest;
}

pub fn verify(alloc: std.mem.Allocator, path: []const u8) !std.json.Value {
    var archive = try archiveOpen(alloc, path);
    defer archive.close();
    return verifyArchive(alloc, &archive);
}

// --------------------------------------------------------------- source scan

const Selected = struct {
    name: []const u8,
    source_index: usize,
    source_rel: []const u8,
    size: u64,
    sha256: [64]u8,
    mode: u32,
};

fn openSourceRelative(rootfd: linux.fd_t, rel: []const u8) !fsutil.Fd {
    var current = rootfd;
    var it = std.mem.splitScalar(u8, rel, '/');
    var final_name: []const u8 = "";
    while (it.next()) |part| {
        if (it.peek() == null) {
            final_name = part;
            break;
        }
        const next = try openDirectoryAt(current, part);
        if (current != rootfd) _ = linux.close(current);
        current = next.fd;
    }
    if (final_name.len == 0) return error.InvalidName;
    const out = openFileAt(current, final_name, false, false, false, 0);
    if (current != rootfd) _ = linux.close(current);
    return out;
}

fn readSourceBounded(alloc: std.mem.Allocator, fd: fsutil.Fd, initial_size: u64) ![]u8 {
    if (initial_size > MAX_MEMBER) return error.MemberTooLarge;
    const expected = std.math.cast(usize, initial_size) orelse return error.MemberTooLarge;
    const data = try alloc.alloc(u8, expected);
    errdefer alloc.free(data);
    var done: usize = 0;
    while (done < data.len) {
        const n = try fd.read(data[done..]);
        if (n == 0) return error.SourceChanged;
        done += n;
        if (done > MAX_MEMBER) return error.MemberTooLarge;
    }
    var extra: [1]u8 = undefined;
    const n = try fd.read(&extra);
    if (n != 0) return error.SourceChanged;
    return data;
}

fn walkSource(alloc: std.mem.Allocator, fd: fsutil.Fd, prefix: []const u8, out: *std.array_list.Managed([]u8)) !void {
    const dir = fsutil.Dir{ .fd = fd.fd };
    const names = try dir.listNames(alloc);
    for (names) |name| {
        if (!std.unicode.utf8ValidateSlice(name)) return error.InvalidName;
        const st = (try statAt(fd.fd, name, true)) orelse continue;
        const rel = if (prefix.len == 0)
            try alloc.dupe(u8, name)
        else
            try std.fmt.allocPrint(alloc, "{s}/{s}", .{ prefix, name });
        if (linux.S.ISDIR(st.mode)) {
            const child = try openDirectoryAt(fd.fd, name);
            try walkSource(alloc, child, rel, out);
            child.close();
        } else if (linux.S.ISREG(st.mode)) {
            try out.append(rel);
        }
    }
}

fn lessStrings(_: void, a: []u8, b: []u8) bool {
    return std.mem.lessThan(u8, a, b);
}

fn buildManifest(alloc: std.mem.Allocator, now: i64, selected: []const Selected) !std.json.Value {
    var entries = std.json.Array.init(alloc);
    for (selected) |item| {
        var entry = std.json.Value{ .object = .{} };
        try entry.object.put(alloc, "path", .{ .string = item.name });
        try entry.object.put(alloc, "size", .{ .integer = @intCast(item.size) });
        const digest = try alloc.dupe(u8, item.sha256[0..]);
        try entry.object.put(alloc, "sha256", .{ .string = digest });
        try entry.object.put(alloc, "mode", .{ .integer = @intCast(item.mode) });
        try entries.append(entry);
    }
    var manifest = std.json.Value{ .object = .{} };
    try manifest.object.put(alloc, "schemaVersion", .{ .integer = 2 });
    try manifest.object.put(alloc, "kind", .{ .string = "state" });
    try manifest.object.put(alloc, "platform", .{ .string = "linux" });
    try manifest.object.put(alloc, "createdAtEpochSeconds", .{ .integer = now });
    try manifest.object.put(alloc, "candidateVersion", .{ .string = "1.0.0" });
    try manifest.object.put(alloc, "entries", .{ .array = entries });
    return manifest;
}

// ---------------------------------------------------------------- ZIP write

const WrittenMember = struct {
    name: []const u8,
    crc: u32,
    size: u32,
    mode: u32,
    offset: u32,
};

fn appendU16(buf: []u8, offset: usize, value: u16) void {
    std.mem.writeInt(u16, buf[offset..][0..2], value, .little);
}

fn appendU32(buf: []u8, offset: usize, value: u32) void {
    std.mem.writeInt(u32, buf[offset..][0..4], value, .little);
}

fn zipNameFlags(name: []const u8) u16 {
    for (name) |c| if (c >= 0x80) return 0x800;
    return 0;
}

fn writeLocalHeader(fd: fsutil.Fd, name: []const u8, crc: u32, size: u32) !void {
    var h: [30]u8 = std.mem.zeroes([30]u8);
    appendU32(&h, 0, local_file_header);
    appendU16(&h, 4, 20);
    appendU16(&h, 6, zipNameFlags(name));
    appendU16(&h, 8, 0);
    appendU16(&h, 10, FIXED_DOS_TIME);
    appendU16(&h, 12, FIXED_DOS_DATE);
    appendU32(&h, 14, crc);
    appendU32(&h, 18, size);
    appendU32(&h, 22, size);
    appendU16(&h, 26, @intCast(name.len));
    appendU16(&h, 28, 0);
    try fd.writeAll(&h);
    try fd.writeAll(name);
}

fn writeCentralHeader(fd: fsutil.Fd, item: WrittenMember) !void {
    var h: [46]u8 = std.mem.zeroes([46]u8);
    appendU32(&h, 0, central_file_header);
    appendU16(&h, 4, (3 << 8) | 20); // Unix creator, ZIP 2.0 reader
    appendU16(&h, 6, zipNameFlags(item.name));
    appendU16(&h, 8, 0);
    appendU16(&h, 10, 0);
    appendU16(&h, 12, FIXED_DOS_TIME);
    appendU16(&h, 14, FIXED_DOS_DATE);
    appendU32(&h, 16, item.crc);
    appendU32(&h, 20, item.size);
    appendU32(&h, 24, item.size);
    appendU16(&h, 28, @intCast(item.name.len));
    appendU16(&h, 30, 0);
    appendU16(&h, 32, 0);
    appendU16(&h, 34, 0);
    appendU16(&h, 36, 0);
    appendU32(&h, 38, (@as(u32, linux.S.IFREG) | item.mode) << 16);
    appendU32(&h, 42, item.offset);
    try fd.writeAll(&h);
    try fd.writeAll(item.name);
}

fn writeEndCentral(fd: fsutil.Fd, count: usize, central_size: u32, central_offset: u32) !void {
    var h: [22]u8 = std.mem.zeroes([22]u8);
    appendU32(&h, 0, end_central_header);
    appendU16(&h, 4, 0);
    appendU16(&h, 6, 0);
    appendU16(&h, 8, @intCast(count));
    appendU16(&h, 10, @intCast(count));
    appendU32(&h, 12, central_size);
    appendU32(&h, 16, central_offset);
    appendU16(&h, 20, 0);
    try fd.writeAll(&h);
}

const PublishState = struct {
    parent_path: []const u8,
    output_name: []const u8,
    temp_name: []const u8,
    previous_name: []const u8,
    had_previous: bool,
    previous_created: bool,
    published: bool,
};

fn cleanupPublishedFailure(parentfd: linux.fd_t, state: *PublishState) !void {
    if (!state.published) {
        try unlinkAt(parentfd, state.temp_name, false);
        if (state.previous_created) {
            try unlinkAt(parentfd, state.previous_name, false);
            state.previous_created = false;
        }
        return;
    }
    if (state.had_previous and state.previous_created) {
        try renameAt(parentfd, state.previous_name, parentfd, state.output_name);
        state.previous_created = false;
        try fsyncFd(parentfd);
    } else {
        try unlinkAt(parentfd, state.output_name, false);
        try fsyncFd(parentfd);
    }
}

pub fn create(alloc: std.mem.Allocator, out_path: []const u8, sources: []const Source, now: i64) !std.json.Value {
    if (now < 0) return error.TimestampInvalid;
    if (sources.len > MAX_ENTRIES) return error.TooManyEntries;

    var selected = std.array_list.Managed(Selected).init(alloc);
    var total: u64 = 0;

    for (sources, 0..) |source, source_index| {
        if (source.label.len == 0 or source.label.len > 255 or
            std.mem.indexOfAny(u8, source.label, "/\\") != null or
            std.mem.eql(u8, source.label, ".") or std.mem.eql(u8, source.label, "..") or
            std.mem.indexOfScalar(u8, source.label, 0) != null)
        {
            return error.SourceLabelInvalid;
        }
        const root_absolute = try secureAbsolute(alloc, source.root);
        const rootfd = openSecureDirPath(alloc, root_absolute) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        defer rootfd.close();

        // The reference's safe_content sees the full source path as well as
        // the archive path.  A denied host ancestor therefore excludes the
        // whole source, while the logical path checks below also cover label.
        if (deniedPath(root_absolute)) continue;

        var paths = std.array_list.Managed([]u8).init(alloc);
        try walkSource(alloc, rootfd, "", &paths);
        std.mem.sort([]u8, paths.items, {}, lessStrings);

        for (paths.items) |rel| {
            const fd = try openSourceRelative(rootfd.fd, rel);
            const st = try fsutil.fdStat(fd);
            if (!linux.S.ISREG(st.mode)) {
                fd.close();
                continue;
            }
            if (st.size > MAX_MEMBER) {
                fd.close();
                continue;
            }
            const data = try readSourceBounded(alloc, fd, st.size);
            fd.close();
            const logical = try std.fmt.allocPrint(alloc, "data/{s}/{s}", .{ source.label, rel });
            const safe = try safeContent(alloc, logical, data) and try safeContent(alloc, rel, data);
            if (!safe) continue;

            var digest_raw: [32]u8 = undefined;
            std.crypto.hash.sha2.Sha256.hash(data, &digest_raw, .{});
            const digest = std.fmt.bytesToHex(digest_raw, .lower);
            const mode: u32 = @intCast(st.mode & 0o777);
            total += data.len;
            if (selected.items.len + 1 > MAX_ENTRIES or total > MAX_TOTAL)
                return error.BackupLimitsExceeded;
            try selected.append(.{
                .name = logical,
                .source_index = source_index,
                .source_rel = rel,
                .size = data.len,
                .sha256 = digest,
                .mode = mode,
            });
        }
    }

    const manifest = try buildManifest(alloc, now, selected.items);
    try validateManifest(alloc, manifest);
    var manifest_bytes = try util.canonicalAlloc(alloc, manifest);
    manifest_bytes = try alloc.realloc(manifest_bytes, manifest_bytes.len + 1);
    manifest_bytes[manifest_bytes.len - 1] = '\n';
    if (manifest_bytes.len > MAX_MANIFEST) return error.ManifestTooLarge;
    if (total + manifest_bytes.len > MAX_TOTAL) return error.BackupLimitsExceeded;

    const out_absolute = try secureAbsolute(alloc, out_path);
    const pc = parentAndName(out_absolute);
    if (pc.name.len == 0 or pc.name.len > 255) return error.OutputPathInvalid;
    const parentfd = try createSecureDirs(alloc, pc.parent);
    defer parentfd.close();

    if (try statAt(parentfd.fd, pc.name, true)) |st| {
        if (linux.S.ISLNK(st.mode) or !linux.S.ISREG(st.mode)) return error.OutputNotRegular;
    }
    const had_previous = (try statAt(parentfd.fd, pc.name, true)) != null;
    const temp_token = randomToken(12);
    const previous_token = randomToken(8);
    const temp_name = try std.fmt.allocPrint(alloc, ".{s}.backup.{s}", .{ pc.name, temp_token });
    const previous_name = try std.fmt.allocPrint(alloc, ".{s}.previous.{s}", .{ pc.name, previous_token });

    var state = PublishState{
        .parent_path = pc.parent,
        .output_name = pc.name,
        .temp_name = temp_name,
        .previous_name = previous_name,
        .had_previous = had_previous,
        .previous_created = false,
        .published = false,
    };

    var records = std.array_list.Managed(WrittenMember).init(alloc);
    var offset: u32 = 0;
    var success = false;
    errdefer if (!success) {
        cleanupPublishedFailure(parentfd.fd, &state) catch {};
    };

    const temp = try openFileAt(parentfd.fd, temp_name, true, true, true, 0o600);
    var temp_closed = false;
    defer if (!temp_closed) temp.close();

    // MANIFEST.json is first, exactly as in the Python writer.
    {
        var crc = std.hash.Crc32.init();
        crc.update(manifest_bytes);
        try writeLocalHeader(temp, MANIFEST_NAME, crc.final(), @intCast(manifest_bytes.len));
        try temp.writeAll(manifest_bytes);
        try records.append(.{
            .name = MANIFEST_NAME,
            .crc = crc.final(),
            .size = @intCast(manifest_bytes.len),
            .mode = 0o600,
            .offset = offset,
        });
        offset += 30 + @as(u32, @intCast(MANIFEST_NAME.len)) + @as(u32, @intCast(manifest_bytes.len));
    }

    // Re-open each selected file through its recorded source index and verify
    // that bytes/mode did not change between filtering and archive publication.
    for (selected.items) |item| {
        if (item.source_index >= sources.len) return error.SourceChanged;
        const root_path = sources[item.source_index].root;
        const root_absolute = try secureAbsolute(alloc, root_path);
        const rootfd = try openSecureDirPath(alloc, root_absolute);
        const fd = openSourceRelative(rootfd.fd, item.source_rel) catch |err| {
            rootfd.close();
            return err;
        };
        const st = fsutil.fdStat(fd) catch |err| {
            fd.close();
            return err;
        };
        if (!linux.S.ISREG(st.mode) or st.size != item.size) {
            fd.close();
            return error.SourceChanged;
        }
        const data = readSourceBounded(alloc, fd, item.size) catch |err| {
            fd.close();
            return err;
        };
        fd.close();
        rootfd.close();
        defer alloc.free(data);
        const digest = util.sha256Hex(data);
        if (!std.mem.eql(u8, &digest, &item.sha256)) return error.SourceChanged;
        var crc = std.hash.Crc32.init();
        crc.update(data);
        const crc_value = crc.final();
        const size32: u32 = @intCast(data.len);
        try writeLocalHeader(temp, item.name, crc_value, size32);
        try temp.writeAll(data);
        try records.append(.{
            .name = item.name,
            .crc = crc_value,
            .size = size32,
            .mode = item.mode,
            .offset = offset,
        });
        offset += 30 + @as(u32, @intCast(item.name.len)) + size32;
    }

    const central_offset = offset;
    for (records.items) |record| {
        try writeCentralHeader(temp, record);
        offset += 46 + @as(u32, @intCast(record.name.len));
    }
    const central_size = offset - central_offset;
    try writeEndCentral(temp, records.items.len, central_size, central_offset);
    try temp.sync();
    temp.close();
    temp_closed = true;

    if (had_previous) {
        try linkAt(parentfd.fd, pc.name, parentfd.fd, previous_name);
        state.previous_created = true;
    }
    try renameAt(parentfd.fd, temp_name, parentfd.fd, pc.name);
    state.published = true;
    try fsyncFd(parentfd.fd);

    success = true;
    if (state.previous_created) {
        // Publication is committed.  Failure to remove the redundant previous
        // hardlink leaves a hidden recovery leftover; it must not roll back the
        // new archive or report that creation failed after a durable publish.
        unlinkAt(parentfd.fd, previous_name, false) catch {};
        fsyncFd(parentfd.fd) catch {};
    }
    return manifest;
}

// ------------------------------------------------------------------- restore

const Journal = struct {
    staging: []const u8,
    previous: []const u8,
    had_target: bool,
};

fn validJournalSibling(target_name: []const u8, value: []const u8, kind: []const u8) bool {
    if (value.len == 0 or std.mem.indexOfAny(u8, value, "/\\") != null) return false;
    if (std.mem.eql(u8, value, ".") or std.mem.eql(u8, value, "..")) return false;
    const prefix = std.fmt.allocPrint(std.heap.page_allocator, ".{s}.{s}.", .{ target_name, kind }) catch return false;
    defer std.heap.page_allocator.free(prefix);
    return std.mem.startsWith(u8, value, prefix) and value.len > prefix.len;
}

fn removeTreeAt(alloc: std.mem.Allocator, parentfd: linux.fd_t, name: []const u8) !void {
    const st = (try statAt(parentfd, name, true)) orelse return;
    if (linux.S.ISDIR(st.mode)) {
        const child = try openDirectoryAt(parentfd, name);
        const dir = fsutil.Dir{ .fd = child.fd };
        const names = try dir.listNames(alloc);
        for (names) |entry| try removeTreeAt(alloc, child.fd, entry);
        child.close();
        try unlinkAt(parentfd, name, true);
    } else {
        // Symlinks are unlinked themselves; this function never traverses one.
        try unlinkAt(parentfd, name, false);
    }
}

fn recoverJournal(alloc: std.mem.Allocator, parentfd: linux.fd_t, target_name: []const u8, journal_name: []const u8) !void {
    const st = (try statAt(parentfd, journal_name, true)) orelse return;
    if (!linux.S.ISREG(st.mode)) return error.RestoreJournalUnsafe;
    const fd = try openFileAt(parentfd, journal_name, false, false, false, 0);
    defer fd.close();
    const data = try fd.readToEndAlloc(alloc, MAX_JOURNAL);
    const record = parseJson(alloc, data) catch return error.RestoreJournalUnreadable;
    if (record != .object or
        valueInt(record, "schemaVersion") != 1 or
        !std.mem.eql(u8, valueStr(record, "target") orelse "", target_name))
    {
        return error.RestoreJournalInvalid;
    }
    const stage_name = valueStr(record, "staging") orelse return error.RestoreJournalInvalid;
    const old_name = valueStr(record, "previous") orelse return error.RestoreJournalInvalid;
    if (!validJournalSibling(target_name, stage_name, "restore") or
        !validJournalSibling(target_name, old_name, "previous"))
    {
        return error.RestoreJournalInvalid;
    }
    const had_target = switch (record.object.get("hadTarget") orelse return error.RestoreJournalInvalid) {
        .bool => |b| b,
        else => return error.RestoreJournalInvalid,
    };

    const target_st = try statAt(parentfd, target_name, true);
    const old_st = try statAt(parentfd, old_name, true);
    const stage_st = try statAt(parentfd, stage_name, true);
    if (old_st) |info| if (linux.S.ISLNK(info.mode) or !linux.S.ISDIR(info.mode)) return error.RestoreJournalUnsafe;
    if (stage_st) |info| if (linux.S.ISLNK(info.mode) or !linux.S.ISDIR(info.mode)) return error.RestoreJournalUnsafe;
    if (target_st) |info| if (linux.S.ISLNK(info.mode) or !linux.S.ISDIR(info.mode)) return error.TargetUnsafe;

    if (target_st) |info| {
        if (linux.S.ISLNK(info.mode)) return error.RestoreJournalUnsafe;
        if (old_st != null) try removeTreeAt(alloc, parentfd, old_name);
    } else if (had_target and old_st != null) {
        try renameAt(parentfd, old_name, parentfd, target_name);
        try fsyncFd(parentfd);
    } else if (!had_target and stage_st != null) {
        try renameAt(parentfd, stage_name, parentfd, target_name);
        try fsyncFd(parentfd);
    } else if (had_target and old_st == null) {
        return error.RestoreJournalInvalid;
    }

    if ((try statAt(parentfd, stage_name, true)) != null) try removeTreeAt(alloc, parentfd, stage_name);
    if ((try statAt(parentfd, old_name, true)) != null) try removeTreeAt(alloc, parentfd, old_name);
    try unlinkAt(parentfd, journal_name, false);
    try fsyncFd(parentfd);
}

fn directoryEmpty(alloc: std.mem.Allocator, parentfd: linux.fd_t, name: []const u8) !bool {
    const fd = try openDirectoryAt(parentfd, name);
    defer fd.close();
    const dir = fsutil.Dir{ .fd = fd.fd };
    const names = try dir.listNames(alloc);
    return names.len == 0;
}

fn writeStagedFile(alloc: std.mem.Allocator, parentfd: linux.fd_t, stage_name: []const u8, normalized_entry: []const u8, data: []const u8, mode: u32) !void {
    var current = try openDirectoryAt(parentfd, stage_name);
    var close_current = true;
    defer if (close_current) current.close();

    if (!std.mem.startsWith(u8, normalized_entry, "data/")) return error.InvalidEntryPath;
    const beneath = normalized_entry[5..];
    var it = std.mem.splitScalar(u8, beneath, '/');
    var final_name: ?[]const u8 = null;
    while (it.next()) |part| {
        if (it.peek() == null) {
            final_name = part;
            break;
        }
        const next = openDirectoryAt(current.fd, part) catch |err| switch (err) {
            error.FileNotFound => blk: {
                try mkdirAt(current.fd, part, 0o700);
                try fsyncFd(current.fd);
                break :blk try openDirectoryAt(current.fd, part);
            },
            else => return err,
        };
        if (close_current) current.close();
        current = next;
        close_current = true;
    }
    const name = final_name orelse return error.InvalidEntryPath;
    if (try statAt(current.fd, name, true)) |st| {
        if (!linux.S.ISREG(st.mode)) return error.UnsafeRestoreTarget;
    }

    const token = randomToken(12);
    const temporary = try std.fmt.allocPrint(alloc, ".rxa-write-{s}", .{token});
    const fd = try openFileAt(current.fd, temporary, true, true, true, 0o600);
    var closed = false;
    errdefer if (!closed) fd.close();
    var renamed = false;
    errdefer {
        if (!closed) fd.close();
        if (!renamed) unlinkAt(current.fd, temporary, false) catch {};
    }
    try fd.writeAll(data);
    try fd.setModeStrict(mode);
    try fd.sync();
    fd.close();
    closed = true;
    try renameAt(current.fd, temporary, current.fd, name);
    renamed = true;
    try fsyncFd(current.fd);
}

fn createJournal(alloc: std.mem.Allocator, parentfd: linux.fd_t, journal_name: []const u8, record: std.json.Value) !void {
    const bytes_no_nl = try util.canonicalAlloc(alloc, record);
    const bytes = try std.fmt.allocPrint(alloc, "{s}\n", .{bytes_no_nl});
    const token = randomToken(12);
    const temporary = try std.fmt.allocPrint(alloc, ".rxa-journal-{s}.tmp", .{token});
    const fd = try openFileAt(parentfd, temporary, true, true, true, 0o600);
    var closed = false;
    errdefer if (!closed) fd.close();
    try fd.writeAll(bytes);
    try fd.sync();
    fd.close();
    closed = true;
    try linkAt(parentfd, temporary, parentfd, journal_name);
    try unlinkAt(parentfd, temporary, false);
    try fsyncFd(parentfd);
}

pub fn restore(alloc: std.mem.Allocator, archive_path: []const u8, target_path: []const u8, force: bool) !std.json.Value {
    var archive = try archiveOpen(alloc, archive_path);
    defer archive.close();
    const manifest = try verifyArchive(alloc, &archive);

    const target_absolute = try secureAbsolute(alloc, target_path);
    const pc = parentAndName(target_absolute);
    if (pc.name.len == 0 or std.mem.eql(u8, pc.name, ".") or std.mem.eql(u8, pc.name, ".."))
        return error.TargetInvalid;
    const parentfd = try openSecureDirPath(alloc, pc.parent);
    defer parentfd.close();

    const journal_name = try std.fmt.allocPrint(alloc, ".{s}.restore-journal.json", .{pc.name});
    try recoverJournal(alloc, parentfd.fd, pc.name, journal_name);

    const target_st = try statAt(parentfd.fd, pc.name, true);
    if (target_st) |st| {
        if (linux.S.ISLNK(st.mode) or !linux.S.ISDIR(st.mode)) return error.TargetUnsafe;
        if (!force and !(try directoryEmpty(alloc, parentfd.fd, pc.name)))
            return error.TargetNonEmpty;
    }

    if ((try statAt(parentfd.fd, journal_name, true)) != null) return error.RestoreJournalExists;
    const had_target = target_st != null;
    const suffix = randomToken(12);
    const stage_name = try std.fmt.allocPrint(alloc, ".{s}.restore.{s}", .{ pc.name, suffix });
    const old_name = try std.fmt.allocPrint(alloc, ".{s}.previous.{s}", .{ pc.name, suffix });

    try mkdirAt(parentfd.fd, stage_name, 0o700);
    const stage_fd = try openDirectoryAt(parentfd.fd, stage_name);
    switch (linux.errno(linux.fchmod(stage_fd.fd, 0o700))) {
        .SUCCESS => {},
        else => return error.IoFailure,
    }
    stage_fd.close();
    try fsyncFd(parentfd.fd);

    var old_moved = false;
    var target_published = false;
    var journal_created = false;
    var succeeded = false;

    errdefer if (!succeeded and !target_published) {
        // Before staging -> target, the old directory is still the authoritative
        // target.  Restore it and clean staging.  If any step fails, leave the
        // durable journal and recovery material in place.
        var recovery_complete = true;
        if (old_moved) {
            renameAt(parentfd.fd, old_name, parentfd.fd, pc.name) catch {
                recovery_complete = false;
            };
            if (recovery_complete) old_moved = false;
        }
        if (old_moved) {
            recovery_complete = false;
        } else {
            removeTreeAt(alloc, parentfd.fd, stage_name) catch {
                recovery_complete = false;
            };
        }
        if (recovery_complete and journal_created) {
            unlinkAt(parentfd.fd, journal_name, false) catch {
                recovery_complete = false;
            };
        }
    };

    const entries = manifest.object.get("entries").?.array;
    for (entries.items) |entry| {
        const raw_path = valueStr(entry, "path").?;
        const index = archive.find(raw_path) orelse return error.CoverageMismatch;
        {
            const content = try archive.readMember(alloc, index);
            defer alloc.free(content.data);
            if (!std.mem.eql(u8, &content.sha256, valueStr(entry, "sha256").?))
                return error.MemberDigestMismatch;
            const normalized = archive.members[index].normalized;
            try writeStagedFile(
                alloc,
                parentfd.fd,
                stage_name,
                normalized,
                content.data,
                @intCast(valueInt(entry, "mode").?),
            );
        }
    }

    var record = std.json.Value{ .object = .{} };
    try record.object.put(alloc, "schemaVersion", .{ .integer = 1 });
    try record.object.put(alloc, "target", .{ .string = pc.name });
    try record.object.put(alloc, "staging", .{ .string = stage_name });
    try record.object.put(alloc, "previous", .{ .string = old_name });
    try record.object.put(alloc, "hadTarget", .{ .bool = had_target });
    try createJournal(alloc, parentfd.fd, journal_name, record);
    journal_created = true;

    if (had_target) {
        try renameAt(parentfd.fd, pc.name, parentfd.fd, old_name);
        old_moved = true;
        try fsyncFd(parentfd.fd);
    }
    try renameAt(parentfd.fd, stage_name, parentfd.fd, pc.name);
    target_published = true;
    try fsyncFd(parentfd.fd);

    if (old_moved) {
        try removeTreeAt(alloc, parentfd.fd, old_name);
        old_moved = false;
    }
    try unlinkAt(parentfd.fd, journal_name, false);
    journal_created = false;
    try fsyncFd(parentfd.fd);
    succeeded = true;
    return manifest;
}

// --------------------------------------------------------------------- tests

test "safe relative paths match PurePosixPath normalization" {
    const a = std.testing.allocator;
    const normalized = try safeRelative(a, "data//runtime/./state.json");
    defer a.free(normalized);
    try std.testing.expectEqualStrings("data/runtime/state.json", normalized);
    try std.testing.expectError(error.UnsafePath, safeRelative(a, "data/runtime/../x"));
    try std.testing.expectError(error.UnsafePath, safeRelative(a, "/data/runtime/x"));
}

test "secret keys markers and denied names are rejected" {
    const a = std.testing.allocator;
    try std.testing.expect(try safeContent(a, "data/runtime/state.json", "{\"safe\":true}"));
    try std.testing.expect(!(try safeContent(a, "data/runtime/state.json", "{\"nested\":{\"private_key\":\"x\"}}")));
    try std.testing.expect(!(try safeContent(a, "data/runtime/state.json", "{\"x\":\"vless://secret\"}")));
    try std.testing.expect(!(try safeContent(a, "data/runtime/token", "{\"safe\":true}")));
    try std.testing.expect(!(try safeContent(a, "data/runtime/token.json", "{\"safe\":true}")));
    try std.testing.expect(!(try safeContent(a, "data/runtime/./token.json", "{\"safe\":true}")));
    try std.testing.expect(!(try safeContent(a, "data/runtime/PRIVATE.KEY", "{\"safe\":true}")));
    try std.testing.expect(!(try safeContent(a, "data/runtime/id_rsa.pub", "{\"safe\":true}")));
    try std.testing.expect(!(try safeContent(a, "data/runtime/token.json.backup", "{\"safe\":true}")));
    try std.testing.expect(try safeContent(a, "data/runtime/generation.json", "{\"safe\":true}"));
    try std.testing.expect(!(try safeContent(a, "data/runtime/state.json", "not json")));
}
