//! Canonical JSON, SHA-256 and fail-closed filesystem primitives.
//!
//! The canonical JSON encoding is byte-compatible with the Python reference
//! oracle: `json.dumps(v, sort_keys=True, separators=(",", ":"),
//! ensure_ascii=False, allow_nan=False).encode()`.
const std = @import("std");

pub const Allocator = std.mem.Allocator;
pub const Value = std.json.Value;
pub const Parsed = std.json.Parsed(Value);

pub const Error = error{
    InvalidJson,
    NonCanonicalNumber,
    UnsafePath,
    SymlinkRejected,
    NotFound,
    TooLarge,
};

/// Process environment, installed by every entrypoint from the `std.process.Init`
/// value. Zig 0.17 no longer exposes a global `std.posix.getenv`, and reading
/// the environment through an explicitly installed block keeps the fault
/// injection / path overrides working without a libc dependency.
var environ_block: std.process.Environ = .empty;

pub fn setEnviron(e: std.process.Environ) void {
    environ_block = e;
}

pub fn getenv(name: []const u8) ?[]const u8 {
    if (std.process.Environ.getPosix(environ_block, name)) |v| return v;
    return null;
}

/// Environment vector for direct `execve` calls. The block installed by the
/// process entrypoint remains owned by Zig startup for the process lifetime.
pub fn execEnv() [*:null]const ?[*:0]const u8 {
    if (@import("builtin").os.tag == .linux) {
        if (environ_block.block.slice.len != 0) return @ptrCast(environ_block.block.slice.ptr);
    }
    return @ptrCast(&[_:null]?[*:0]const u8{null});
}

pub fn parse(alloc: Allocator, bytes: []const u8) !Parsed {
    return std.json.parseFromSlice(Value, alloc, bytes, .{
        .allocate = .alloc_always,
    }) catch return Error.InvalidJson;
}

// ------------------------------------------------------------ map allocation

/// Zig 0.17 made `std.json.ObjectMap` allocator-explicit: every insertion needs
/// a gpa. Rather than threading one through ~700 call sites, the allocator of
/// the value currently being built is tracked per thread:
///
///   * inside a request the worker installs its arena (see
///     `RuntimeService.handle`), so the whole response tree is released at
///     once when the request ends,
///   * outside a request (startup, config loading) the process allocator is
///     used for long-lived state,
///   * long-lived values that are mutated while serving a request re-detach
///     themselves with `util.clone(self.alloc, ...)` afterwards (see
///     `AutoPolicy.save`), so nothing persistent ever points into an arena.
threadlocal var scratch_alloc: ?Allocator = null;

pub fn setScratch(a: ?Allocator) ?Allocator {
    const prev = scratch_alloc;
    scratch_alloc = a;
    return prev;
}

pub fn scratch() Allocator {
    return scratch_alloc orelse std.heap.smp_allocator;
}

/// Small futex-free mutex. Zig 0.17's `std.Io.Mutex` requires an Io instance
/// for every lock; the critical sections here are a few instructions long
/// (counters, worker registry), so an atomic spinlock with a yield is simpler
/// and cannot be cancelled or starved by an Io driver.
pub const SpinLock = struct {
    state: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    pub fn lock(self: *SpinLock) void {
        var spins: u32 = 0;
        while (self.state.cmpxchgWeak(false, true, .acquire, .monotonic) != null) {
            spins += 1;
            if (spins > 64) {
                std.Thread.yield() catch {};
                spins = 0;
            } else {
                std.atomic.spinLoopHint();
            }
        }
    }

    pub fn unlock(self: *SpinLock) void {
        self.state.store(false, .release);
    }
};

/// Process-wide mutex for critical sections that are long enough (file I/O,
/// a full audit-chain scan) that spinning would starve the other workers:
/// spin briefly, then block in futex_wait until the owner wakes us. This is
/// the primitive that serializes access to shared mutable state such as an
/// AuditLog's in-memory segment list.
pub const Mutex = struct {
    state: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),

    pub fn lock(self: *Mutex) void {
        var spins: u32 = 0;
        while (true) {
            if (self.state.cmpxchgWeak(0, 1, .acquire, .monotonic) == null) return;
            if (spins < 256) {
                spins += 1;
                std.atomic.spinLoopHint();
                continue;
            }
            // Only blocks while the word still reads "locked"; the owner's
            // unlock() publishes 0 and wakes one waiter (no lost wakeup,
            // because we re-check the word in the loop above).
            _ = std.os.linux.futex_4arg(&self.state, .{ .cmd = .WAIT, .private = true }, 1, null);
            spins = 0;
        }
    }

    pub fn unlock(self: *Mutex) void {
        self.state.store(0, .release);
        _ = std.os.linux.futex_3arg(&self.state, .{ .cmd = .WAKE, .private = true }, 1);
    }
};

threadlocal var cached_tid: u32 = 0;

fn currentTid() u32 {
    if (cached_tid == 0) cached_tid = @intCast(std.os.linux.gettid());
    return cached_tid;
}

/// Reentrant version of `Mutex`. Shared components (the audit log is the first
/// user) have public entry points that legitimately call each other - verify()
/// runs refresh() and reconcile(), commitEvent() runs refresh() - so the lock
/// must not deadlock on its own nesting. Only the owner thread touches
/// `depth`, and the owner is published atomically.
pub const RecursiveMutex = struct {
    state: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    owner: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    depth: u32 = 0,

    pub fn lock(self: *RecursiveMutex) void {
        const tid = currentTid();
        if (self.owner.load(.acquire) == tid) {
            self.depth += 1;
            return;
        }
        var spins: u32 = 0;
        while (true) {
            if (self.state.cmpxchgWeak(0, 1, .acquire, .monotonic) == null) break;
            if (spins < 256) {
                spins += 1;
                std.atomic.spinLoopHint();
                continue;
            }
            _ = std.os.linux.futex_4arg(&self.state, .{ .cmd = .WAIT, .private = true }, 1, null);
            spins = 0;
        }
        self.owner.store(tid, .release);
        self.depth = 1;
    }

    pub fn unlock(self: *RecursiveMutex) void {
        if (self.depth > 1) {
            self.depth -= 1;
            return;
        }
        self.depth = 0;
        self.owner.store(0, .release);
        self.state.store(0, .release);
        _ = std.os.linux.futex_3arg(&self.state, .{ .cmd = .WAKE, .private = true }, 1);
    }
};

// ---------------------------------------------------------------- constructors

pub fn newObj() Value {
    return .{ .object = .{} };
}

pub fn objAlloc(alloc: Allocator) Value {
    _ = alloc;
    return .{ .object = .{} };
}

pub fn arrAlloc(alloc: Allocator) Value {
    return .{ .array = std.json.Array.init(alloc) };
}

pub fn s(v: []const u8) Value {
    return .{ .string = v };
}

pub fn i(v: i64) Value {
    return .{ .integer = v };
}

pub fn b(v: bool) Value {
    return .{ .bool = v };
}

pub fn nul() Value {
    return .null;
}

pub fn put(obj: *Value, key: []const u8, val: Value) !void {
    try obj.object.put(scratch(), key, val);
}

pub fn putStr(obj: *Value, key: []const u8, val: []const u8) !void {
    try obj.object.put(scratch(), key, s(val));
}

pub fn putInt(obj: *Value, key: []const u8, val: i64) !void {
    try obj.object.put(scratch(), key, i(val));
}

pub fn putBool(obj: *Value, key: []const u8, val: bool) !void {
    try obj.object.put(scratch(), key, b(val));
}

pub fn append(arr: *Value, val: Value) !void {
    try arr.array.append(val);
}

pub fn get(v: Value, key: []const u8) ?Value {
    return switch (v) {
        .object => |o| o.get(key),
        else => null,
    };
}

pub fn getStr(v: Value, key: []const u8) ?[]const u8 {
    const x = get(v, key) orelse return null;
    return switch (x) {
        .string => |sx| sx,
        else => null,
    };
}

pub fn getInt(v: Value, key: []const u8) ?i64 {
    const x = get(v, key) orelse return null;
    return switch (x) {
        // bool is not an int in the Python contract.
        .integer => |iv| iv,
        else => null,
    };
}

pub fn getBool(v: Value, key: []const u8) ?bool {
    const x = get(v, key) orelse return null;
    return switch (x) {
        .bool => |bv| bv,
        else => null,
    };
}

pub fn isObj(v: Value) bool {
    return switch (v) {
        .object => true,
        else => false,
    };
}

pub fn isArr(v: Value) bool {
    return switch (v) {
        .array => true,
        else => false,
    };
}

pub fn isStr(v: Value) bool {
    return switch (v) {
        .string => true,
        else => false,
    };
}

pub fn isInt(v: Value) bool {
    return switch (v) {
        .integer => true,
        else => false,
    };
}

pub fn isBool(v: Value) bool {
    return switch (v) {
        .bool => true,
        else => false,
    };
}

pub fn clone(alloc: Allocator, v: Value) !Value {
    return switch (v) {
        .null => .null,
        .bool => |x| .{ .bool = x },
        .integer => |x| .{ .integer = x },
        .float => |x| .{ .float = x },
        .number_string => |x| .{ .number_string = try alloc.dupe(u8, x) },
        .string => |x| .{ .string = try alloc.dupe(u8, x) },
        .array => |a| blk: {
            var out = std.json.Array.init(alloc);
            for (a.items) |item| try out.append(try clone(alloc, item));
            break :blk .{ .array = out };
        },
        .object => |o| blk: {
            var out: std.json.ObjectMap = .{};
            var it = o.iterator();
            while (it.next()) |e| try out.put(alloc, try alloc.dupe(u8, e.key_ptr.*), try clone(alloc, e.value_ptr.*));
            break :blk .{ .object = out };
        },
    };
}

// ---------------------------------------------------------------- redaction

pub const SENSITIVE = [_][]const u8{
    "privatekey", "password",   "token",         "secret",   "uuid",
    "shortid",    "credential", "authorization", "vless://",
};

fn containsSensitive(haystack: []const u8) bool {
    // Case-insensitive substring search without allocating.
    for (SENSITIVE) |needle| {
        var j: usize = 0;
        while (j + needle.len <= haystack.len) : (j += 1) {
            var match = true;
            for (needle, 0..) |c, k| {
                if (std.ascii.toLower(haystack[j + k]) != c) {
                    match = false;
                    break;
                }
            }
            if (match) return true;
        }
    }
    return false;
}

fn keySensitive(key: []const u8) bool {
    return containsSensitive(key);
}

pub fn redact(alloc: Allocator, v: Value, key: []const u8) !Value {
    if (keySensitive(key)) return .{ .string = "<redacted>" };
    return switch (v) {
        .object => |o| blk: {
            var out: std.json.ObjectMap = .{};
            var it = o.iterator();
            while (it.next()) |e| {
                try out.put(alloc, try alloc.dupe(u8, e.key_ptr.*), try redact(alloc, e.value_ptr.*, e.key_ptr.*));
            }
            break :blk .{ .object = out };
        },
        .array => |a| blk: {
            var out = std.json.Array.init(alloc);
            for (a.items) |item| try out.append(try redact(alloc, item, key));
            break :blk .{ .array = out };
        },
        .string => |x| if (containsSensitive(x)) .{ .string = "<redacted>" } else .{ .string = x },
        else => v,
    };
}

// ---------------------------------------------------------------- canonical JSON

/// Minimal buffered writer used by the canonical/pretty encoders. Zig 0.17
/// removed `ArrayList.writer()`, and the JSON contract here is a byte-for-byte
/// match with Python, so the encoder keeps writing into one array.
pub const Buf = struct {
    list: *std.array_list.Managed(u8),
    alloc: Allocator,

    pub fn writeAll(self: Buf, bytes: []const u8) !void {
        try self.list.appendSlice(bytes);
    }

    pub fn writeByte(self: Buf, byte: u8) !void {
        try self.list.append(byte);
    }

    pub fn print(self: Buf, comptime fmt: []const u8, args: anytype) !void {
        const text = try std.fmt.allocPrint(self.alloc, fmt, args);
        defer self.alloc.free(text);
        try self.list.appendSlice(text);
    }
};

pub fn canonicalAlloc(alloc: Allocator, v: Value) ![]u8 {
    var out = std.array_list.Managed(u8).init(alloc);
    const w = Buf{ .list = &out, .alloc = alloc };
    try writeCanonical(w, v);
    return out.toOwnedSlice();
}

pub fn writeCanonical(w: anytype, v: Value) !void {
    switch (v) {
        .null => try w.writeAll("null"),
        .bool => |x| try w.writeAll(if (x) "true" else "false"),
        .integer => |x| try w.print("{d}", .{x}),
        .float => |x| {
            if (std.math.isNan(x) or std.math.isInf(x)) return Error.NonCanonicalNumber;
            // Python repr(float) shortest round-trip; `{d}` emits the shortest
            // decimal form as well for the values this protocol carries.
            try w.print("{d}", .{x});
        },
        .number_string => |x| try w.writeAll(x),
        .string => |x| try writeString(w, x),
        .array => |a| {
            try w.writeByte('[');
            for (a.items, 0..) |item, idx| {
                if (idx != 0) try w.writeByte(',');
                try writeCanonical(w, item);
            }
            try w.writeByte(']');
        },
        .object => |o| {
            try w.writeByte('{');
            var keys = std.array_list.Managed([]const u8).init(std.heap.page_allocator);
            defer keys.deinit();
            var it = o.iterator();
            while (it.next()) |e| try keys.append(e.key_ptr.*);
            std.mem.sort([]const u8, keys.items, {}, struct {
                fn lt(_: void, a: []const u8, bb: []const u8) bool {
                    return std.mem.lessThan(u8, a, bb);
                }
            }.lt);
            for (keys.items, 0..) |k, idx| {
                if (idx != 0) try w.writeByte(',');
                try writeString(w, k);
                try w.writeByte(':');
                try writeCanonical(w, o.get(k).?);
            }
            try w.writeByte('}');
        },
    }
}

pub fn writeString(w: anytype, str: []const u8) !void {
    try w.writeByte('"');
    for (str) |c| {
        switch (c) {
            '"' => try w.writeAll("\\\""),
            '\\' => try w.writeAll("\\\\"),
            '\n' => try w.writeAll("\\n"),
            '\r' => try w.writeAll("\\r"),
            '\t' => try w.writeAll("\\t"),
            0x08 => try w.writeAll("\\b"),
            0x0c => try w.writeAll("\\f"),
            0x00...0x07, 0x0b, 0x0e...0x1f => {
                const hex = "0123456789abcdef";
                try w.writeAll("\\u00");
                try w.writeByte(hex[(c >> 4) & 0xf]);
                try w.writeByte(hex[c & 0xf]);
            },
            else => try w.writeByte(c),
        }
    }
    try w.writeByte('"');
}

// ---------------------------------------------------------------- sha256

pub fn sha256(bytes: []const u8) [32]u8 {
    var out: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &out, .{});
    return out;
}

pub fn sha256Hex(bytes: []const u8) [64]u8 {
    const d = sha256(bytes);
    return std.fmt.bytesToHex(d, .lower);
}

pub fn digestHex(alloc: Allocator, v: Value) ![64]u8 {
    const bytes = try canonicalAlloc(alloc, v);
    return sha256Hex(bytes);
}

pub fn digestAlloc(alloc: Allocator, v: Value) ![]u8 {
    const hex = try digestHex(alloc, v);
    return alloc.dupe(u8, &hex);
}

pub fn sha1(bytes: []const u8) [20]u8 {
    var out: [20]u8 = undefined;
    std.crypto.hash.Sha1.hash(bytes, &out, .{});
    return out;
}

/// RFC 4122 v5 UUID (SHA-1) using the DNS namespace, matching Python's
/// uuid.uuid5(uuid.NAMESPACE_DNS, name).
pub fn uuid5Dns(name: []const u8) [36]u8 {
    const ns = [_]u8{
        0x6b, 0xa7, 0xb8, 0x10, 0x9d, 0xad, 0x11, 0xd1,
        0x80, 0xb4, 0x00, 0xc0, 0x4f, 0xd4, 0x30, 0xc8,
    };
    var h = std.crypto.hash.Sha1.init(.{});
    h.update(&ns);
    h.update(name);
    var out: [20]u8 = undefined;
    h.final(&out);
    out[6] = (out[6] & 0x0f) | 0x50;
    out[8] = (out[8] & 0x3f) | 0x80;
    var text: [36]u8 = undefined;
    const hex = "0123456789abcdef";
    var oi: usize = 0;
    for (out[0..16], 0..) |byte, idx| {
        if (idx == 4 or idx == 6 or idx == 8 or idx == 10) {
            text[oi] = '-';
            oi += 1;
        }
        text[oi] = hex[(byte >> 4) & 0xf];
        text[oi + 1] = hex[byte & 0xf];
        oi += 2;
    }
    return text;
}

// ---------------------------------------------------------------- small helpers

pub fn nowSeconds() i64 {
    // Test-only deterministic clock used by the equivalence harness. Never set
    // in production units.
    if (getenv("RILL_TEST_NOW_EPOCH_SECONDS")) |v| {
        if (std.fmt.parseInt(i64, v, 10) catch null) |fixed| return fixed;
    }
    var ts: std.os.linux.timespec = undefined;
    _ = std.os.linux.clock_gettime(.REALTIME, &ts);
    return @intCast(ts.sec);
}

/// Entropy without std.crypto.random (removed in 0.17): getrandom(2) with a
/// /dev/urandom fallback. Used for request ids and unique temp-file suffixes.
pub fn randomBytes(buf: []u8) void {
    var off: usize = 0;
    while (off < buf.len) {
        const rc = std.os.linux.getrandom(buf.ptr + off, buf.len - off, 0);
        switch (std.os.linux.errno(rc)) {
            .SUCCESS => {
                if (rc == 0) break;
                off += rc;
            },
            .INTR => continue,
            else => break,
        }
    }
    if (off == buf.len) return;
    var f = @import("fsutil.zig").openReadNoFollow("/dev/urandom") catch return;
    defer f.close();
    _ = f.readAll(buf[off..]) catch 0;
}

/// Scratch directory for tests. Zig 0.17's `std.testing.tmpDir` hands back an
/// `Io.Dir`; the test code here only needs a path, so create a unique
/// directory under TMPDIR (or /tmp) instead.
pub fn testTmpDir(alloc: Allocator, tag: []const u8) ![]u8 {
    var rand: [8]u8 = undefined;
    randomBytes(&rand);
    const hex = std.fmt.bytesToHex(rand, .lower);
    const root = getenv("TMPDIR") orelse "/tmp";
    const path = try std.fmt.allocPrint(alloc, "{s}/rxa-{s}-{s}", .{ root, tag, hex });
    @import("fsutil.zig").mkdirp(path) catch return FsErr.Io;
    return path;
}

pub const FsErr = error{Io};

/// Path-owning scratch directory used by the unit tests.
pub const TestTmp = struct {
    alloc: Allocator,
    path: []u8,

    pub fn init(tag: []const u8) !TestTmp {
        const alloc = std.testing.allocator;
        return .{ .alloc = alloc, .path = try testTmpDir(alloc, tag) };
    }

    pub fn pathBuf(self: *TestTmp) []const u8 {
        return self.path;
    }

    pub fn deinit(self: *TestTmp) void {
        _ = @import("fsutil.zig").removeTree(self.path) catch {};
        self.alloc.free(self.path);
    }
};

pub fn sleepMillis(ms: u64) void {
    const req = std.os.linux.timespec{
        .sec = @intCast(ms / 1000),
        .nsec = @intCast((ms % 1000) * std.time.ns_per_ms),
    };
    var rem: std.os.linux.timespec = undefined;
    _ = std.os.linux.nanosleep(&req, &rem);
}

pub fn nanoTimestamp() i128 {
    var ts: std.os.linux.timespec = undefined;
    _ = std.os.linux.clock_gettime(.MONOTONIC, &ts);
    return @as(i128, ts.sec) * std.time.ns_per_s + ts.nsec;
}

pub fn nowMillis() i64 {
    var ts: std.os.linux.timespec = undefined;
    _ = std.os.linux.clock_gettime(.MONOTONIC, &ts);
    return @as(i64, @intCast(ts.sec)) * 1000 + @divTrunc(@as(i64, @intCast(ts.nsec)), 1_000_000);
}

pub fn eql(x: []const u8, y: []const u8) bool {
    return std.mem.eql(u8, x, y);
}

pub fn startsWith(a: []const u8, prefix: []const u8) bool {
    return std.mem.startsWith(u8, a, prefix);
}

pub fn endsWith(a: []const u8, suffix: []const u8) bool {
    return std.mem.endsWith(u8, a, suffix);
}

pub fn parseI64(v: Value) ?i64 {
    return switch (v) {
        .integer => |x| x,
        .number_string => |x| std.fmt.parseInt(i64, x, 10) catch null,
        else => null,
    };
}

/// Python `str(value)` for the scalar types used in digests/evidence.
pub fn pyStrAlloc(alloc: Allocator, v: Value) ![]u8 {
    return switch (v) {
        .null => alloc.dupe(u8, "None"),
        .bool => |x| alloc.dupe(u8, if (x) "True" else "False"),
        .integer => |x| std.fmt.allocPrint(alloc, "{d}", .{x}),
        .float => |x| std.fmt.allocPrint(alloc, "{d}", .{x}),
        .number_string => |x| alloc.dupe(u8, x),
        .string => |x| alloc.dupe(u8, x),
        .array => |a| blk: {
            var out = std.array_list.Managed(u8).init(alloc);
            try out.append('[');
            for (a.items, 0..) |item, idx| {
                if (idx != 0) try out.appendSlice(", ");
                const piece = try pyStrAlloc(alloc, item);
                try out.appendSlice(piece);
            }
            try out.append(']');
            break :blk try out.toOwnedSlice();
        },
        .object => |o| blk: {
            var out = std.array_list.Managed(u8).init(alloc);
            try out.append('{');
            var first = true;
            var it = o.iterator();
            while (it.next()) |e| {
                if (!first) try out.appendSlice(", ");
                first = false;
                const key_piece = try pyStrAlloc(alloc, .{ .string = e.key_ptr.* });
                try out.appendSlice(key_piece);
                try out.appendSlice(": ");
                const piece = try pyStrAlloc(alloc, e.value_ptr.*);
                try out.appendSlice(piece);
            }
            try out.append('}');
            break :blk try out.toOwnedSlice();
        },
    };
}

/// Python `json.dumps(v, sort_keys=True, ensure_ascii=False, indent=2)`.
pub fn prettyAlloc(alloc: Allocator, v: Value) ![]u8 {
    var out = std.array_list.Managed(u8).init(alloc);
    const w = Buf{ .list = &out, .alloc = alloc };
    try writePretty(w, v, 0);
    return out.toOwnedSlice();
}

fn writePretty(w: anytype, v: Value, level: usize) !void {
    switch (v) {
        .object => |o| {
            if (o.count() == 0) {
                try w.writeAll("{}");
                return;
            }
            var keys = std.array_list.Managed([]const u8).init(std.heap.page_allocator);
            defer keys.deinit();
            var it = o.iterator();
            while (it.next()) |e| try keys.append(e.key_ptr.*);
            std.mem.sort([]const u8, keys.items, {}, struct {
                fn lt(_: void, a: []const u8, bb: []const u8) bool {
                    return std.mem.lessThan(u8, a, bb);
                }
            }.lt);
            try w.writeAll("{\n");
            for (keys.items, 0..) |k, idx| {
                if (idx != 0) try w.writeAll(",\n");
                try writeIndent(w, level + 1);
                try writeString(w, k);
                try w.writeAll(": ");
                try writePretty(w, o.get(k).?, level + 1);
            }
            try w.writeByte('\n');
            try writeIndent(w, level);
            try w.writeByte('}');
        },
        .array => |a| {
            if (a.items.len == 0) {
                try w.writeAll("[]");
                return;
            }
            try w.writeAll("[\n");
            for (a.items, 0..) |item, idx| {
                if (idx != 0) try w.writeAll(",\n");
                try writeIndent(w, level + 1);
                try writePretty(w, item, level + 1);
            }
            try w.writeByte('\n');
            try writeIndent(w, level);
            try w.writeByte(']');
        },
        else => try writeCanonical(w, v),
    }
}

fn writeIndent(w: anytype, level: usize) !void {
    var n: usize = 0;
    while (n < level * 2) : (n += 1) try w.writeByte(' ');
}

/// Python `json.dumps(v, sort_keys=True, ensure_ascii=False)` with the default
/// separators (", ", ": "), used by selector-value digest material.
pub fn pyJsonDumps(alloc: Allocator, v: Value) ![]u8 {
    var out = std.array_list.Managed(u8).init(alloc);
    const w = Buf{ .list = &out, .alloc = alloc };
    try writePyJson(w, v, alloc);
    return out.toOwnedSlice();
}

fn writePyJson(w: anytype, v: Value, alloc: Allocator) !void {
    switch (v) {
        .null => try w.writeAll("null"),
        .bool => |x| try w.writeAll(if (x) "true" else "false"),
        .integer => |x| try w.print("{d}", .{x}),
        .float => |x| try w.print("{d}", .{x}),
        .number_string => |x| try w.writeAll(x),
        .string => |x| try writeString(w, x),
        .array => |a| {
            try w.writeByte('[');
            for (a.items, 0..) |item, idx| {
                if (idx != 0) try w.writeAll(", ");
                try writePyJson(w, item, alloc);
            }
            try w.writeByte(']');
        },
        .object => |o| {
            try w.writeByte('{');
            var keys = std.array_list.Managed([]const u8).init(alloc);
            defer keys.deinit();
            var it = o.iterator();
            while (it.next()) |e| try keys.append(e.key_ptr.*);
            std.mem.sort([]const u8, keys.items, {}, struct {
                fn lt(_: void, a: []const u8, bb: []const u8) bool {
                    return std.mem.lessThan(u8, a, bb);
                }
            }.lt);
            for (keys.items, 0..) |k, idx| {
                if (idx != 0) try w.writeAll(", ");
                try writeString(w, k);
                try w.writeAll(": ");
                try writePyJson(w, o.get(k).?, alloc);
            }
            try w.writeByte('}');
        },
    }
}
