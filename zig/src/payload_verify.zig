//! Native manifest/ELF verification for canonical static payloads.
//! The rules mirror scripts/native_payload_check.py; unknown manifest fields,
//! missing entrypoints, size/digest mismatches and dynamic/wrong-arch ELFs are
//! rejected before a binary is staged or executed.
const std = @import("std");
const util = @import("util.zig");
const fs = @import("fsutil.zig");

pub const MAX_MANIFEST_BYTES = 1024 * 1024;
pub const MAX_BINARY_BYTES = 32 * 1024 * 1024;
pub const MANIFEST_KEYS = [_][]const u8{
    "schemaVersion", "target",       "cpu",   "zigVersion", "optimize", "linkage",
    "buildCommit",   "sourceSha256", "files",
};
pub const ENTRY_KEYS = [_][]const u8{ "name", "bytes", "sha256" };
pub const PRODUCTION_ENTRYPOINTS = [_][]const u8{
    "rill-xray-agent",
    "rill-xray-agent-agent",
    "rill-xray-agent-apply",
    "rill-xray-agent-auto-evaluate",
    "rill-xray-agent-install",
    "rill-xray-agent-manage",
    "rill-xray-agent-observer",
    "rill-xray-agent-rillml",
    "rill-xray-agent-root-policy",
    "rill-xray-agent-runtime",
};
pub const BASE_ENTRYPOINTS = [_][]const u8{
    "rill-xray-agent-agent",       "rill-xray-agent-auto-evaluate",
    "rill-xray-agent-root-policy", "rill-xray-agent-runtime",
};

fn in(list: []const []const u8, value: []const u8) bool {
    for (list) |x| if (std.mem.eql(u8, x, value)) return true;
    return false;
}

fn exactKeys(v: util.Value, expected: []const []const u8) bool {
    if (!util.isObj(v)) return false;
    // A present JSON null is a value; do not use util.get() here because it
    // cannot distinguish missing from null in optional manifest fields.
    for (expected) |key| if (v.object.get(key) == null) return false;
    var it = v.object.iterator();
    while (it.next()) |e| if (!in(expected, e.key_ptr.*)) return false;
    return true;
}

fn hex64(s: []const u8) bool {
    if (s.len != 64) return false;
    for (s) |c| if (std.ascii.toLower(c) != c or !std.ascii.isHex(c)) return false;
    return true;
}

fn commit40(s: []const u8) bool {
    if (s.len != 0 and s.len != 40) return false;
    for (s) |c| if (!std.ascii.isHex(c) or std.ascii.toLower(c) != c) return false;
    return true;
}

pub const Target = struct { class: u8, machine: u16, arm_hard: bool };

pub fn target(triple: []const u8) ?Target {
    if (std.mem.eql(u8, triple, "x86_64-linux-musl")) return .{ .class = 2, .machine = 62, .arm_hard = false };
    if (std.mem.eql(u8, triple, "aarch64-linux-musl")) return .{ .class = 2, .machine = 183, .arm_hard = false };
    if (std.mem.eql(u8, triple, "arm-linux-musleabihf")) return .{ .class = 1, .machine = 40, .arm_hard = true };
    return null;
}

pub fn elfIdentity(raw: []const u8, triple: []const u8) bool {
    const want = target(triple) orelse return false;
    const min: usize = if (want.class == 2) 64 else 52;
    if (raw.len < min or !std.mem.eql(u8, raw[0..4], "\x7fELF")) return false;
    if (raw[4] != want.class or raw[5] != 1 or raw[6] != 1) return false;
    if (raw.len < 20) return false;
    const e_type = std.mem.readInt(u16, raw[16..18], .little);
    const e_machine = std.mem.readInt(u16, raw[18..20], .little);
    const e_version = std.mem.readInt(u32, raw[20..24], .little);
    if (e_machine != want.machine or (e_type != 2 and e_type != 3) or e_version != 1) return false;
    const phoff: u64 = if (want.class == 2) std.mem.readInt(u64, raw[32..40], .little) else std.mem.readInt(u32, raw[28..32], .little);
    const e_flags: u32 = if (want.class == 2) std.mem.readInt(u32, raw[48..52], .little) else std.mem.readInt(u32, raw[36..40], .little);
    const ehsize = if (want.class == 2) std.mem.readInt(u16, raw[52..54], .little) else std.mem.readInt(u16, raw[40..42], .little);
    const phentsize = if (want.class == 2) std.mem.readInt(u16, raw[54..56], .little) else std.mem.readInt(u16, raw[42..44], .little);
    const phnum = if (want.class == 2) std.mem.readInt(u16, raw[56..58], .little) else std.mem.readInt(u16, raw[44..46], .little);
    if (ehsize != if (want.class == 2) @as(u16, 64) else 52) return false;
    if ((phentsize != if (want.class == 2) @as(u16, 56) else 32) or phnum == 0) return false;
    if (want.arm_hard and e_flags & 0x400 == 0) return false;
    if (phoff < min) return false;
    if (phoff + @as(u64, phnum) * phentsize > raw.len) return false;
    var loads: usize = 0;
    var i: usize = 0;
    while (i < phnum) : (i += 1) {
        const start: usize = @intCast(phoff + @as(u64, i) * phentsize);
        const p_type = std.mem.readInt(u32, raw[start..][0..4], .little);
        if (p_type == 2 or p_type == 3) return false; // PT_DYNAMIC / PT_INTERP
        if (p_type == 1) loads += 1;
    }
    return loads > 0;
}

pub const Record = struct { value: util.Value, files: util.Value };

pub fn verifyDirectory(alloc: std.mem.Allocator, root: []const u8, triple: []const u8, expect_commit: []const u8, expect_source: []const u8) !Record {
    if (!fs.isDirNoFollow(root)) return error.InvalidRoot;
    const manifest_path = try std.fmt.allocPrint(alloc, "{s}/manifest.json", .{root});
    defer alloc.free(manifest_path);
    const manifest_bytes = try fs.readFileAlloc(alloc, manifest_path, MAX_MANIFEST_BYTES);
    defer alloc.free(manifest_bytes);
    const parsed = try util.parse(alloc, manifest_bytes);
    const m = parsed.value;
    if (!exactKeys(m, &MANIFEST_KEYS)) return error.InvalidManifest;
    if (util.getInt(m, "schemaVersion") != 1) return error.InvalidManifest;
    if (!std.mem.eql(u8, util.getStr(m, "target") orelse "", triple)) return error.InvalidManifest;
    const cpu = util.getStr(m, "cpu") orelse "";
    if (cpu.len == 0 or cpu.len > 64) return error.InvalidManifest;
    if (!std.mem.eql(u8, util.getStr(m, "zigVersion") orelse "", "0.17.1")) return error.InvalidManifest;
    if (!std.mem.eql(u8, util.getStr(m, "optimize") orelse "", "ReleaseSafe")) return error.InvalidManifest;
    if (!std.mem.eql(u8, util.getStr(m, "linkage") orelse "", "static")) return error.InvalidManifest;
    const source = util.getStr(m, "sourceSha256") orelse "";
    if (!hex64(source)) return error.InvalidManifest;
    const commit = util.getStr(m, "buildCommit") orelse "";
    if (!commit40(commit)) return error.InvalidManifest;
    if (expect_commit.len > 0 and !std.mem.eql(u8, expect_commit, commit)) return error.CommitMismatch;
    if (expect_source.len > 0 and !std.mem.eql(u8, expect_source, source)) return error.SourceMismatch;
    const files = util.get(m, "files") orelse return error.InvalidManifest;
    if (!util.isArr(files) or files.array.items.len == 0) return error.InvalidManifest;
    var seen = std.StringHashMap(void).init(alloc);
    defer seen.deinit();
    var installed = util.objAlloc(alloc);
    for (files.array.items) |entry| {
        if (!exactKeys(entry, &ENTRY_KEYS)) return error.InvalidManifest;
        const name = util.getStr(entry, "name") orelse return error.InvalidManifest;
        if (!in(&PRODUCTION_ENTRYPOINTS, name) or seen.contains(name)) return error.InvalidManifest;
        try seen.put(name, {});
        const size = util.getInt(entry, "bytes") orelse -1;
        if (size <= 0 or size > MAX_BINARY_BYTES) return error.InvalidManifest;
        const expected_hex = util.getStr(entry, "sha256") orelse "";
        if (!hex64(expected_hex)) return error.InvalidManifest;
        const bin_path = try std.fmt.allocPrint(alloc, "{s}/bin/{s}", .{ root, name });
        defer alloc.free(bin_path);
        const raw = try fs.readFileAlloc(alloc, bin_path, MAX_BINARY_BYTES);
        defer alloc.free(raw);
        if (raw.len != size) return error.SizeMismatch;
        const got = util.sha256Hex(raw);
        if (!std.mem.eql(u8, &got, expected_hex)) return error.DigestMismatch;
        if (!elfIdentity(raw, triple)) return error.InvalidElf;
        var info = util.objAlloc(alloc);
        try util.putStr(&info, "sha256", try alloc.dupe(u8, &got));
        try util.putInt(&info, "bytes", @intCast(raw.len));
        try installed.object.put(util.scratch(), name, info);
    }
    for (BASE_ENTRYPOINTS) |name| if (!seen.contains(name)) return error.MissingEntrypoint;

    var record = util.objAlloc(alloc);
    try util.putInt(&record, "schemaVersion", 1);
    try util.putStr(&record, "implementation", "zig");
    try util.putStr(&record, "target", triple);
    try util.putStr(&record, "cpu", cpu);
    try util.putStr(&record, "libc", "musl");
    try util.putStr(&record, "zigVersion", "0.17.1");
    try util.putStr(&record, "optimize", "ReleaseSafe");
    try util.putStr(&record, "linkage", "static");
    try util.putStr(&record, "buildCommit", commit);
    try util.putStr(&record, "sourceSha256", source);
    try util.put(&record, "files", installed);
    return .{ .value = record, .files = files };
}
