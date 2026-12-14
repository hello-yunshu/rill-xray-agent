//! Production peer authorization: which local UIDs may talk to the Runtime /
//! Agent sockets.
//!
//! The Python reference (`peer_auth.production_allowed_uids`) never hardcodes
//! a numeric service UID; it resolves root (0), the current process owner and
//! the service account at runtime, and appends any explicitly authorized
//! operators. This module restores that contract for the native runtime.
//!
//! Rules that must hold:
//!   * an explicitly configured empty allowlist denies EVERYONE (it is never
//!     reinterpreted as "open"),
//!   * an unset configuration resolves the production identities instead,
//!   * `SO_PEERCRED` failures are rejected by `ipc.AccessControl` (fail-closed),
//!   * `--allow-open` is only accepted in an explicit test-mode environment.
const std = @import("std");
const fs = @import("fsutil.zig");
const util = @import("util.zig");

pub const Allocator = std.mem.Allocator;
pub const DEFAULT_SERVICE_USER = "rill-xray-agent";
pub const TEST_MODE_ENV = "RILL_ALLOW_OPEN_TESTS";

pub const Error = error{
    UnsafePasswd,
    Io,
    OutOfMemory,
    TestModeRequired,
};

/// Resolve one passwd account name to its numeric uid. Returns null when the
/// account does not exist; filesystem errors are propagated (an unreadable
/// passwd database must not silently degrade the allowlist).
pub fn lookupUid(alloc: Allocator, name: []const u8) !?u32 {
    if (name.len == 0) return null;
    const data = fs.readFileAllocStrict(alloc, "/etc/passwd", 4 * 1024 * 1024) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    var it = std.mem.splitScalar(u8, data, '\n');
    while (it.next()) |line| {
        if (line.len == 0 or line[0] == '#') continue;
        var fields = std.mem.splitScalar(u8, line, ':');
        const account = fields.next() orelse continue;
        _ = fields.next() orelse continue; // password placeholder
        const uid_text = fields.next() orelse continue;
        if (!util.eql(account, name)) continue;
        return std.fmt.parseInt(u32, uid_text, 10) catch null;
    }
    return null;
}

/// Parse an operator spec: either a decimal UID or an account name.
pub fn resolveOperator(alloc: Allocator, spec: []const u8) !?u32 {
    if (std.fmt.parseInt(u32, spec, 10)) |uid| return uid else |_| {}
    return lookupUid(alloc, spec);
}

/// Whether a configuration must be treated as authoritative. An explicitly
/// supplied allowlist (even a single `--allowed-uid`) is never widened with the
/// production identities; `--strict-allowlist` makes an intentionally empty
/// list possible, which denies every peer.
pub fn isAuthoritative(explicit_len: usize, operator_len: usize, strict_flag: bool) bool {
    return strict_flag or explicit_len > 0 or operator_len > 0;
}

pub const ResolveInput = struct {
    /// Explicit `--allowed-uid` entries.
    explicit: []const u32 = &.{},
    /// Explicit `--operator-user` specs (names or numeric uids).
    operators: []const []const u8 = &.{},
    /// Service account that owns the daemon (systemd `User=`).
    service_user: []const u8 = DEFAULT_SERVICE_USER,
    /// When true the resolved list is EXACTLY the configured entries, so an
    /// empty configuration denies all peers instead of falling back to the
    /// production identities.
    strict: bool = false,
};

pub const Resolved = struct {
    uids: []u32,
    /// Identities that were requested but could not be resolved (unknown
    /// account). Reported so a typo cannot silently narrow or widen the ACL.
    unresolved: []const []const u8,
    strict: bool,
};

/// Build the effective UID allowlist. Deterministic and allocation-bound to
/// `alloc`; the caller keeps the slice for the process lifetime.
pub fn resolve(alloc: Allocator, input: ResolveInput) !Resolved {
    var list = std.array_list.Managed(u32).init(alloc);
    var unresolved = std.array_list.Managed([]const u8).init(alloc);

    if (!input.strict) {
        // root: a privileged operator must always be able to recover.
        try appendUnique(&list, 0);
        // the current process owner (the daemon account)
        const uid = std.os.linux.getuid();
        try appendUnique(&list, uid);
        const euid = std.os.linux.geteuid();
        try appendUnique(&list, euid);
        // the named service account (never a hardcoded number)
        if (try lookupUid(alloc, input.service_user)) |service_uid| {
            try appendUnique(&list, service_uid);
        } else if (!util.eql(input.service_user, DEFAULT_SERVICE_USER)) {
            try unresolved.append(input.service_user);
        }
    }
    for (input.explicit) |uid| try appendUnique(&list, uid);
    for (input.operators) |spec| {
        if (spec.len == 0) continue;
        if (try resolveOperator(alloc, spec)) |uid| {
            try appendUnique(&list, uid);
        } else {
            try unresolved.append(spec);
        }
    }
    std.mem.sort(u32, list.items, {}, std.sort.asc(u32));
    return .{ .uids = try list.toOwnedSlice(), .unresolved = try unresolved.toOwnedSlice(), .strict = input.strict };
}

fn appendUnique(list: *std.array_list.Managed(u32), uid: u32) !void {
    for (list.items) |existing| if (existing == uid) return;
    try list.append(uid);
}

/// `--allow-open` is a test-only relief valve. It must be impossible to reach
/// in production by accident (the audit found it being used to "fix" a broken
/// allowlist), so the process must also declare test mode in its environment.
pub fn allowOpenPermitted() bool {
    const v = util.getenv(TEST_MODE_ENV) orelse return false;
    return util.eql(v, "1");
}

test "explicit empty allowlist denies everyone" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const r = try resolve(a, .{ .strict = true });
    try std.testing.expectEqual(@as(usize, 0), r.uids.len);
}

test "production resolution always includes root and the process owner" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const r = try resolve(a, .{ .operators = &.{"nobody"} });
    var saw_root = false;
    var saw_self = false;
    for (r.uids) |uid| {
        if (uid == 0) saw_root = true;
        if (uid == std.os.linux.getuid()) saw_self = true;
    }
    try std.testing.expect(saw_root);
    try std.testing.expect(saw_self);
    // the allowlist is sorted + deduplicated
    var prev: ?u32 = null;
    for (r.uids) |uid| {
        if (prev) |p| try std.testing.expect(uid > p);
        prev = uid;
    }
}
