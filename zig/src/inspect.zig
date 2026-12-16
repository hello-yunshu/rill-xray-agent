//! Read-only host/config inspection helper for the Python-free manager.
//!
//! The former manager shell called `python3 -c 'json.load(...)...'` for every
//! scalar read plus a `socket.connect()` probe. This binary provides the same
//! primitives natively so a production host needs no interpreter:
//!
//!   rill-xray-agent-inspect get FILE PATH...      (dotted path, e.g. policy.mode)
//!   rill-xray-agent-inspect stdin-get PATH...     (JSON from stdin)
//!   rill-xray-agent-inspect has FILE PATH...
//!   rill-xray-agent-inspect set FILE KEY VALUE    (atomic top-level scalar set)
//!   rill-xray-agent-inspect observe-valid FILE    (freshness + structure)
//!   rill-xray-agent-inspect connect SOCKET        (real connect() probe)
//!
//! Only scalars are printable; objects/arrays are never dumped (the manager has
//! dedicated native paths for those). `set` mutates one top-level scalar in the
//! operator config file and preserves 0640 atomically -- it is never a generic
//! policy editor.
const std = @import("std");
const util = @import("util.zig");
const fs = @import("fsutil.zig");
const ipc = @import("ipc.zig");

pub const Allocator = std.mem.Allocator;
pub const MAX_JSON_BYTES: usize = 32 * 1024 * 1024;
pub const OBSERVATION_MAX_AGE_SECONDS: i64 = 3700;

fn writeOut(bytes: []const u8) void {
    _ = std.os.linux.write(1, bytes.ptr, bytes.len);
}

fn writeErr(bytes: []const u8) void {
    _ = std.os.linux.write(2, bytes.ptr, bytes.len);
}

fn lookup(root: util.Value, path: []const u8) ?util.Value {
    if (path.len == 0) return root;
    var cur = root;
    var it = std.mem.splitScalar(u8, path, '.');
    while (it.next()) |part| {
        if (!util.isObj(cur)) return null;
        cur = util.get(cur, part) orelse return null;
    }
    return cur;
}

/// Render one scalar in the exact shape the shell expects (`true`/`false` for
/// booleans, decimal for numbers, raw bytes for strings).
fn renderScalar(buf: *std.array_list.Managed(u8), value: util.Value) bool {
    switch (value) {
        .string => |str| buf.appendSlice(str) catch return false,
        .integer => |n| {
            var tmp: [32]u8 = undefined;
            const text = std.fmt.bufPrint(&tmp, "{d}", .{n}) catch return false;
            buf.appendSlice(text) catch return false;
        },
        .float => |f| {
            var tmp: [64]u8 = undefined;
            const text = std.fmt.bufPrint(&tmp, "{d}", .{f}) catch return false;
            buf.appendSlice(text) catch return false;
        },
        .bool => |b| buf.appendSlice(if (b) "true" else "false") catch return false,
        else => return false,
    }
    return true;
}

/// One line, space-separated (the Python snippets printed `print(a, b, c)`).
fn emitPaths(alloc: Allocator, root: util.Value, paths: []const [:0]const u8, prefer_result: bool) u8 {
    if (paths.len == 0) return 64;
    const inner = if (prefer_result) (util.get(root, "result") orelse root) else root;
    var line = std.array_list.Managed(u8).init(alloc);
    for (paths, 0..) |p, i| {
        const v = lookup(inner, p) orelse if (prefer_result) (lookup(root, p) orelse {
            writeOut("\n");
            return 1;
        }) else {
            writeOut("\n");
            return 1;
        };
        if (i != 0) line.append(' ') catch return 1;
        if (!renderScalar(&line, v)) {
            writeOut("\n");
            return 1;
        }
    }
    writeOut(line.items);
    writeOut("\n");
    return 0;
}

fn parseFile(alloc: Allocator, path: []const u8) !util.Value {
    const data = try fs.readFileAlloc(alloc, path, MAX_JSON_BYTES);
    const parsed = util.parse(alloc, data) catch return error.InvalidJson;
    return parsed.value;
}

fn parseStdin(alloc: Allocator) !util.Value {
    var out = std.array_list.Managed(u8).init(alloc);
    var buf: [64 * 1024]u8 = undefined;
    while (true) {
        const n = std.os.linux.read(0, &buf, buf.len);
        switch (std.os.linux.errno(n)) {
            .SUCCESS => {
                if (n == 0) break;
                if (out.items.len + n > MAX_JSON_BYTES) return error.TooLarge;
                try out.appendSlice(buf[0..n]);
            },
            .INTR => continue,
            else => return error.Io,
        }
    }
    const parsed = util.parse(alloc, out.items) catch return error.InvalidJson;
    return parsed.value;
}

fn cmdGet(alloc: Allocator, file_path: []const u8, paths: []const [:0]const u8) u8 {
    const root = parseFile(alloc, file_path) catch return 1;
    return emitPaths(alloc, root, paths, false);
}

fn cmdStdin(alloc: Allocator, paths: []const [:0]const u8) u8 {
    const root = parseStdin(alloc) catch return 1;
    return emitPaths(alloc, root, paths, false);
}

fn cmdResultStdin(alloc: Allocator, paths: []const [:0]const u8) u8 {
    const root = parseStdin(alloc) catch return 1;
    return emitPaths(alloc, root, paths, true);
}

fn cmdHas(alloc: Allocator, file_path: []const u8, paths: []const [:0]const u8) u8 {
    const root = parseFile(alloc, file_path) catch return 1;
    if (paths.len == 0) return 64;
    for (paths) |p| {
        const v = lookup(root, p) orelse return 1;
        if (v == .null) return 1;
    }
    return 0;
}

fn coerce(raw: []const u8) util.Value {
    if (util.eql(raw, "true")) return .{ .bool = true };
    if (util.eql(raw, "false")) return .{ .bool = false };
    if (std.fmt.parseInt(i64, raw, 10)) |n| return .{ .integer = n } else |_| {}
    return .{ .string = raw };
}

fn cmdSet(alloc: Allocator, file_path: []const u8, key: []const u8, raw: []const u8) u8 {
    // Parse and mutate with the SAME allocator: an ObjectMap grown through a
    // different gpa than the one that allocated its storage would free foreign
    // memory.
    const prev = util.setScratch(alloc);
    defer _ = util.setScratch(prev);
    var root = parseFile(alloc, file_path) catch return 1;
    if (!util.isObj(root)) return 1;
    root.object.put(util.scratch(), key, coerce(raw)) catch return 1;
    fs.writeJson(alloc, file_path, root, 0o640) catch return 1;
    return 0;
}

fn cmdObserveValid(alloc: Allocator, file_path: []const u8) u8 {
    const root = parseFile(alloc, file_path) catch return 1;
    if (!util.isObj(root)) return 1;
    const captured = util.getInt(root, "capturedAtEpochSeconds") orelse return 1;
    if (captured < util.nowSeconds() - OBSERVATION_MAX_AGE_SECONDS) return 1;
    if (util.get(root, "xrayConfig") == null or util.get(root, "services") == null) return 1;
    return 0;
}

fn cmdConnect(socket_path: []const u8) u8 {
    const fd = ipc.connectUnix(socket_path) catch return 1;
    _ = std.os.linux.close(fd);
    return 0;
}

fn usage() void {
    writeErr(
        \\usage: rill-xray-agent-inspect COMMAND ...
        \\  get FILE PATH...
        \\  stdin-get PATH...
        \\  result-get PATH...     (prefers result.<path>, falls back to <path>)
        \\  has FILE PATH...
        \\  set FILE KEY VALUE
        \\  observe-valid FILE
        \\  connect SOCKET
        \\
    );
}

pub fn dispatch(alloc: Allocator, args: []const [:0]const u8) u8 {
    if (args.len < 2) {
        usage();
        return 64;
    }
    const cmd = args[1];
    const rest = args[2..];
    var code: u8 = 64;
    if (util.eql(cmd, "get") and rest.len >= 2) {
        code = cmdGet(alloc, rest[0], rest[1..]);
    } else if (util.eql(cmd, "stdin-get") and rest.len >= 1) {
        code = cmdStdin(alloc, rest);
    } else if (util.eql(cmd, "result-get") and rest.len >= 1) {
        code = cmdResultStdin(alloc, rest);
    } else if (util.eql(cmd, "has") and rest.len >= 2) {
        code = cmdHas(alloc, rest[0], rest[1..]);
    } else if (util.eql(cmd, "set") and rest.len == 3) {
        code = cmdSet(alloc, rest[0], rest[1], rest[2]);
    } else if (util.eql(cmd, "observe-valid") and rest.len == 1) {
        code = cmdObserveValid(alloc, rest[0]);
    } else if (util.eql(cmd, "connect") and rest.len == 1) {
        code = cmdConnect(rest[0]);
    } else if (util.eql(cmd, "-h") or util.eql(cmd, "--help")) {
        usage();
        code = 0;
    } else {
        usage();
    }
    return code;
}

// --------------------------------------------------------------------- tests

test "lookup walks dotted paths and rejects containers" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const parsed = try util.parse(a, "{\"policy\":{\"mode\":\"normal\",\"n\":3},\"b\":true}");
    try std.testing.expectEqualStrings("normal", lookup(parsed.value, "policy.mode").?.string);
    try std.testing.expectEqual(@as(i64, 3), lookup(parsed.value, "policy.n").?.integer);
    try std.testing.expect(lookup(parsed.value, "b").?.bool);
    try std.testing.expect(lookup(parsed.value, "missing") == null);
    try std.testing.expect(lookup(parsed.value, "policy") != null);
}

test "set coerces booleans and integers and preserves other keys" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = util.TestTmp.init("inspect-set") catch return error.SkipZigTest;
    defer tmp.deinit();
    const path = try std.fmt.allocPrint(a, "{s}/config.json", .{tmp.pathBuf()});
    try fs.writeAtomic(path, "{\"mode\":\"observe-only\",\"n\":1}\n", 0o640);
    try std.testing.expectEqual(@as(u8, 0), cmdSet(a, path, "mode", "normal"));
    try std.testing.expectEqual(@as(u8, 0), cmdSet(a, path, "enabled", "true"));
    try std.testing.expectEqual(@as(u8, 0), cmdSet(a, path, "n", "7"));
    const root = try parseFile(a, path);
    try std.testing.expectEqualStrings("normal", util.getStr(root, "mode").?);
    try std.testing.expect(util.getBool(root, "enabled").?);
    try std.testing.expectEqual(@as(i64, 7), util.getInt(root, "n").?);
}

test "observe-valid rejects stale and incomplete observations" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = util.TestTmp.init("inspect-obs") catch return error.SkipZigTest;
    defer tmp.deinit();
    const path = try std.fmt.allocPrint(a, "{s}/obs.json", .{tmp.pathBuf()});
    var fresh = util.objAlloc(a);
    try util.putInt(&fresh, "capturedAtEpochSeconds", util.nowSeconds());
    try util.put(&fresh, "xrayConfig", util.objAlloc(a));
    try util.put(&fresh, "services", util.objAlloc(a));
    try fs.writeJson(a, path, fresh, 0o640);
    try std.testing.expectEqual(@as(u8, 0), cmdObserveValid(a, path));
    var stale = util.objAlloc(a);
    try util.putInt(&stale, "capturedAtEpochSeconds", util.nowSeconds() - OBSERVATION_MAX_AGE_SECONDS - 10);
    try util.put(&stale, "xrayConfig", util.objAlloc(a));
    try util.put(&stale, "services", util.objAlloc(a));
    try fs.writeJson(a, path, stale, 0o640);
    try std.testing.expectEqual(@as(u8, 1), cmdObserveValid(a, path));
    var incomplete = util.objAlloc(a);
    try util.putInt(&incomplete, "capturedAtEpochSeconds", util.nowSeconds());
    try fs.writeJson(a, path, incomplete, 0o640);
    try std.testing.expectEqual(@as(u8, 1), cmdObserveValid(a, path));
}
