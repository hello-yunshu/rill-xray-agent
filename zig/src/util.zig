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

pub fn parse(alloc: Allocator, bytes: []const u8) !Parsed {
    return std.json.parseFromSlice(Value, alloc, bytes, .{
        .allocate = .alloc_always,
    }) catch return Error.InvalidJson;
}

// ---------------------------------------------------------------- constructors

pub fn newObj() Value {
    return .{ .object = std.json.ObjectMap.init(std.heap.page_allocator) };
}

pub fn objAlloc(alloc: Allocator) Value {
    return .{ .object = std.json.ObjectMap.init(alloc) };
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
    try obj.object.put(key, val);
}

pub fn putStr(obj: *Value, key: []const u8, val: []const u8) !void {
    try obj.object.put(key, s(val));
}

pub fn putInt(obj: *Value, key: []const u8, val: i64) !void {
    try obj.object.put(key, i(val));
}

pub fn putBool(obj: *Value, key: []const u8, val: bool) !void {
    try obj.object.put(key, b(val));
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
            var out = std.json.ObjectMap.init(alloc);
            var it = o.iterator();
            while (it.next()) |e| try out.put(try alloc.dupe(u8, e.key_ptr.*), try clone(alloc, e.value_ptr.*));
            break :blk .{ .object = out };
        },
    };
}

// ---------------------------------------------------------------- redaction

pub const SENSITIVE = [_][]const u8{
    "privatekey", "password", "token", "secret", "uuid",
    "shortid",   "credential", "authorization", "vless://",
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
            var out = std.json.ObjectMap.init(alloc);
            var it = o.iterator();
            while (it.next()) |e| {
                try out.put(e.key_ptr.*, try redact(alloc, e.value_ptr.*, e.key_ptr.*));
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

pub fn canonicalAlloc(alloc: Allocator, v: Value) ![]u8 {
    var out = std.ArrayList(u8).init(alloc);
    try writeCanonical(out.writer(), v);
    return out.toOwnedSlice();
}

pub fn writeCanonical(w: anytype, v: Value) !void {
    switch (v) {
        .null => try w.writeAll("null"),
        .bool => |x| try w.writeAll(if (x) "true" else "false"),
        .integer => |x| try std.fmt.format(w, "{d}", .{x}),
        .float => |x| {
            if (std.math.isNan(x) or std.math.isInf(x)) return Error.NonCanonicalNumber;
            // Python repr(float) shortest round-trip; `{d}` emits the shortest
            // decimal form as well for the values this protocol carries.
            try std.fmt.format(w, "{d}", .{x});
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
            var keys = std.ArrayList([]const u8).init(std.heap.page_allocator);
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
    if (std.posix.getenv("RILL_TEST_NOW_EPOCH_SECONDS")) |v| {
        if (std.fmt.parseInt(i64, v, 10) catch null) |fixed| return fixed;
    }
    return std.time.timestamp();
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
            var out = std.ArrayList(u8).init(alloc);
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
            var out = std.ArrayList(u8).init(alloc);
            try out.append('{');
            var first = true;
            var it = o.iterator();
            while (it.next()) |e| {
                if (!first) try out.appendSlice(", ");
                first = false;
                try writeString(out.writer(), e.key_ptr.*);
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
    var out = std.ArrayList(u8).init(alloc);
    try writePretty(out.writer(), v, 0);
    return out.toOwnedSlice();
}

fn writePretty(w: anytype, v: Value, level: usize) !void {
    switch (v) {
        .object => |o| {
            if (o.count() == 0) {
                try w.writeAll("{}");
                return;
            }
            var keys = std.ArrayList([]const u8).init(std.heap.page_allocator);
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
    var out = std.ArrayList(u8).init(alloc);
    try writePyJson(out.writer(), v, alloc);
    return out.toOwnedSlice();
}

fn writePyJson(w: anytype, v: Value, alloc: Allocator) !void {
    switch (v) {
        .null => try w.writeAll("null"),
        .bool => |x| try w.writeAll(if (x) "true" else "false"),
        .integer => |x| try std.fmt.format(w, "{d}", .{x}),
        .float => |x| try std.fmt.format(w, "{d}", .{x}),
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
            var keys = std.ArrayList([]const u8).init(alloc);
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
