//! Native replacement for `scripts/native_payload_check.py` plus the rest of the
//! static gates the install/upgrade chain runs, so a host without Python can
//! verify a native payload, a canonical bundle, the committed config defaults
//! and the release capability document, and can write `implementation.json`.
//!
//! Rule parity with the Python oracle is exact: the manifest is checked against
//! an allowlist of fields and entrypoints, every byte is hashed from the same
//! descriptor that is staged, and the ELF header is parsed to prove class,
//! endianness, machine, ARM hard-float ABI and static linkage. Accept/reject
//! decisions and the emitted record are byte-equivalent to the Python version;
//! only the human-readable failure wording is Chinese instead of a strerror.
const std = @import("std");
const util = @import("util.zig");
const fsutil = @import("fsutil.zig");

pub const Allocator = std.mem.Allocator;

/// The canonical distribution contains exactly these production entrypoints.
/// Any entrypoint not listed here is rejected
/// instead of being silently installed as an execution entry.
pub const PRODUCTION_ENTRYPOINTS = [_][]const u8{
    "rill-xray-agent",
    "rill-xray-agent-agent",
    "rill-xray-agent-apply",
    "rill-xray-agent-auto-evaluate",
    "rill-xray-agent-inspect",
    "rill-xray-agent-observe",
    "rill-xray-agent-root-policy",
    "rill-xray-agent-runtime",
    "rill-xray-agent-verify",
};

pub const SUPPORTED_TRIPLES = [_][]const u8{
    "x86_64-linux-musl",
    "aarch64-linux-musl",
    "arm-linux-musleabihf",
};

pub const MAX_MANIFEST_BYTES: u64 = 1024 * 1024;
pub const MAX_BINARY_BYTES: u64 = 32 * 1024 * 1024;
const MAX_DOCUMENT_BYTES: u64 = 8 * 1024 * 1024;

const MANIFEST_KEYS = [_][]const u8{
    "schemaVersion",
    "target",
    "cpu",
    "zigVersion",
    "optimize",
    "linkage",
    "buildCommit",
    "sourceSha256",
    "files",
};
const ENTRY_KEYS = [_][]const u8{ "name", "bytes", "sha256" };

const PT_LOAD: u32 = 1;
const PT_DYNAMIC: u32 = 2;
const PT_INTERP: u32 = 3;
const ET_EXEC: u16 = 2;
const ET_DYN: u16 = 3;
const EF_ARM_ABI_FLOAT_HARD: u32 = 0x400;

// ---------------------------------------------------------------- diagnostics

/// A rejection carries a message; `OutOfMemory` is the only other failure.
pub const Failure = error{ Rejected, OutOfMemory };

pub const Diag = struct {
    alloc: Allocator,
    buf: std.array_list.Managed(u8),

    pub fn init(alloc: Allocator) Diag {
        return .{ .alloc = alloc, .buf = std.array_list.Managed(u8).init(alloc) };
    }

    pub fn deinit(self: *Diag) void {
        self.buf.deinit();
    }

    pub fn text(self: *const Diag) []const u8 {
        return self.buf.items;
    }

    pub fn note(self: *Diag, comptime fmt: []const u8, args: anytype) Failure!void {
        const piece = std.fmt.allocPrint(self.alloc, fmt, args) catch return Failure.OutOfMemory;
        defer self.alloc.free(piece);
        self.buf.appendSlice(piece) catch return Failure.OutOfMemory;
    }

    /// Record the failure reason and yield `error.Rejected`.
    pub fn reject(self: *Diag, comptime fmt: []const u8, args: anytype) Failure {
        self.note(fmt, args) catch {};
        return Failure.Rejected;
    }
};

// ------------------------------------------------------------------- helpers

fn isReg(mode: u32) bool {
    return std.os.linux.S.ISREG(mode);
}

fn isDir(mode: u32) bool {
    return std.os.linux.S.ISDIR(mode);
}

fn fsReason(err: anyerror) []const u8 {
    return switch (err) {
        fsutil.FsError.UnsafePath => "路径不安全",
        fsutil.FsError.SymlinkRejected => "符号链接被拒绝",
        fsutil.FsError.NotRegular => "不是普通文件",
        fsutil.FsError.FileNotFound => "不存在",
        fsutil.FsError.AccessDenied => "权限不足",
        fsutil.FsError.NotDir => "不是目录",
        fsutil.FsError.SymLinkLoop => "符号链接循环",
        error.OutOfMemory => "内存不足",
        else => "I/O 错误",
    };
}

fn hexLowerOk(value: []const u8) bool {
    for (value) |c| {
        if (!((c >= '0' and c <= '9') or (c >= 'a' and c <= 'f'))) return false;
    }
    return true;
}

pub fn isHexSha256(value: []const u8) bool {
    return value.len == 64 and hexLowerOk(value);
}

pub fn isHexCommit(value: []const u8) bool {
    return value.len == 40 and hexLowerOk(value);
}

fn inList(list: []const []const u8, value: []const u8) bool {
    for (list) |item| if (util.eql(item, value)) return true;
    return false;
}

pub fn isSupportedTriple(triple: []const u8) bool {
    return inList(&SUPPORTED_TRIPLES, triple);
}

const CpuCharset = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_+-.";

fn cpuCharsetOk(cpu: []const u8) bool {
    for (cpu) |c| if (std.mem.indexOfScalar(u8, CpuCharset, c) == null) return false;
    return true;
}

fn valueRepr(alloc: Allocator, v: util.Value) []const u8 {
    return switch (v) {
        .string => |s| std.fmt.allocPrint(alloc, "'{s}'", .{s}) catch "<字符串>",
        .integer => |i| std.fmt.allocPrint(alloc, "{d}", .{i}) catch "<整数>",
        .float => |f| std.fmt.allocPrint(alloc, "{d}", .{f}) catch "<浮点数>",
        .bool => |b| if (b) "True" else "False",
        .null => "None",
        else => "<复杂值>",
    };
}

fn appendNameList(list: *std.array_list.Managed(u8), names: []const []const u8) Failure!void {
    list.append('[') catch return Failure.OutOfMemory;
    for (names, 0..) |name, index| {
        if (index != 0) list.appendSlice(", ") catch return Failure.OutOfMemory;
        list.append('\'') catch return Failure.OutOfMemory;
        list.appendSlice(name) catch return Failure.OutOfMemory;
        list.append('\'') catch return Failure.OutOfMemory;
    }
    list.append(']') catch return Failure.OutOfMemory;
}

/// Sorted, Python-repr style list of field names used by the reject messages.
fn sortedNameList(alloc: Allocator, names: []const []const u8) Failure![]const u8 {
    const copy = alloc.alloc([]const u8, names.len) catch return Failure.OutOfMemory;
    @memcpy(copy, names);
    std.mem.sort([]const u8, copy, {}, struct {
        fn lt(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lt);
    var text = std.array_list.Managed(u8).init(alloc);
    try appendNameList(&text, copy);
    return text.toOwnedSlice() catch Failure.OutOfMemory;
}

fn objectHas(obj: util.Value, key: []const u8) bool {
    return util.get(obj, key) != null;
}

fn objectKeyCount(obj: util.Value) usize {
    return switch (obj) {
        .object => |o| o.count(),
        else => 0,
    };
}

fn objectKeyAt(obj: util.Value, index: usize) []const u8 {
    var it = obj.object.iterator();
    var i: usize = 0;
    while (it.next()) |entry| : (i += 1) {
        if (i == index) return entry.key_ptr.*;
    }
    return "";
}

// ---------------------------------------------------------------- file input

/// Read a regular, non-symlinked file through one descriptor (O_NOFOLLOW), with
/// the same size ceiling semantics as the Python `_read_regular`.
fn readRegular(alloc: Allocator, diag: *Diag, path: []const u8, limit: u64) Failure![]u8 {
    const f = fsutil.openReadNoFollow(path) catch |err| {
        if (err == fsutil.FsError.NotRegular) return diag.reject("{s}: 不是普通文件", .{path});
        return diag.reject("{s}: 无法安全打开（{s}）", .{ path, fsReason(err) });
    };
    defer f.close();
    const st = fsutil.fdStat(f) catch |err| {
        return diag.reject("{s}: 无法读取文件状态（{s}）", .{ path, fsReason(err) });
    };
    if (st.size > limit) {
        return diag.reject("{s}: 文件大小 {d} 超过上限 {d}", .{ path, st.size, limit });
    }
    var out = std.array_list.Managed(u8).init(alloc);
    var buf: [64 * 1024]u8 = undefined;
    while (true) {
        const n = f.read(&buf) catch |err| {
            return diag.reject("{s}: 读取失败（{s}）", .{ path, fsReason(err) });
        };
        if (n == 0) break;
        if (out.items.len + n > limit) {
            return diag.reject("{s}: 文件内容超过上限 {d}", .{ path, limit });
        }
        out.appendSlice(buf[0..n]) catch return Failure.OutOfMemory;
    }
    return out.toOwnedSlice() catch Failure.OutOfMemory;
}

/// Parse a document into a JSON object. The parsed tree stays alive for the
/// caller's allocator (every caller passes an arena), so the strings it returns
/// remain valid for the whole verification.
fn loadJsonObject(alloc: Allocator, diag: *Diag, path: []const u8, limit: u64, label: []const u8) Failure!util.Value {
    const raw = try readRegular(alloc, diag, path, limit);
    if (!std.unicode.utf8ValidateSlice(raw)) {
        return diag.reject("{s}: {s} 不是合法 JSON（非法 UTF-8）", .{ path, label });
    }
    const parsed = util.parse(alloc, raw) catch return diag.reject("{s}: {s} 不是合法 JSON", .{ path, label });
    if (!util.isObj(parsed.value)) return diag.reject("{s}: {s} 顶层必须是对象", .{ path, label });
    return parsed.value;
}

// ------------------------------------------------------------------ manifest

pub const Entry = struct {
    name: []const u8,
    bytes: u64,
    sha256: []const u8,
};

pub const Record = struct {
    target: []const u8,
    cpu: []const u8,
    zig_version: []const u8,
    optimize: []const u8,
    linkage: []const u8,
    build_commit: []const u8,
    source_sha256: []const u8,
    files: []const Installed,

    pub const Installed = struct {
        name: []const u8,
        bytes: u64,
        sha256: [64]u8,
    };

    /// The exact record shape Python's `stage()` returns.
    pub fn toValue(self: Record, alloc: Allocator) !util.Value {
        var obj = util.objAlloc(alloc);
        try util.putInt(&obj, "schemaVersion", 1);
        try util.putStr(&obj, "implementation", "zig");
        try util.putStr(&obj, "target", self.target);
        try util.putStr(&obj, "cpu", self.cpu);
        try util.putStr(&obj, "libc", "musl");
        try util.putStr(&obj, "zigVersion", self.zig_version);
        try util.putStr(&obj, "optimize", self.optimize);
        try util.putStr(&obj, "linkage", self.linkage);
        try util.putStr(&obj, "buildCommit", self.build_commit);
        try util.putStr(&obj, "sourceSha256", self.source_sha256);
        var files = util.objAlloc(alloc);
        for (self.files) |item| {
            var entry = util.objAlloc(alloc);
            // The digest is copied out of the loop variable so the recorded
            // string does not alias a stack slot that the next iteration reuses.
            const sha_text = try alloc.dupe(u8, &item.sha256);
            try util.putInt(&entry, "bytes", @intCast(item.bytes));
            try util.putStr(&entry, "sha256", sha_text);
            try util.put(&files, item.name, entry);
        }
        try util.put(&obj, "files", files);
        return obj;
    }
};

fn validateManifest(alloc: Allocator, diag: *Diag, manifest: util.Value, triple: []const u8) Failure![]Entry {
    var unknown = std.array_list.Managed([]const u8).init(alloc);
    var missing = std.array_list.Managed([]const u8).init(alloc);
    const key_count = objectKeyCount(manifest);
    var index: usize = 0;
    while (index < key_count) : (index += 1) {
        const key = objectKeyAt(manifest, index);
        if (!inList(&MANIFEST_KEYS, key)) unknown.append(key) catch return Failure.OutOfMemory;
    }
    for (MANIFEST_KEYS) |key| {
        if (!objectHas(manifest, key)) missing.append(key) catch return Failure.OutOfMemory;
    }
    if (unknown.items.len != 0) {
        const listed = try sortedNameList(alloc, unknown.items);
        return diag.reject("manifest 含未知字段: {s}", .{listed});
    }
    if (missing.items.len != 0) {
        const listed = try sortedNameList(alloc, missing.items);
        return diag.reject("manifest 缺少字段: {s}", .{listed});
    }

    const schema = util.get(manifest, "schemaVersion").?;
    if (!util.isInt(schema) or schema.integer != 1) {
        return diag.reject("manifest schemaVersion 必须是整数 1", .{});
    }
    const target_value = util.get(manifest, "target").?;
    const target = util.getStr(manifest, "target");
    if (target == null or !util.eql(target.?, triple)) {
        return diag.reject("manifest target {s} != '{s}'", .{ valueRepr(alloc, target_value), triple });
    }
    if (!isSupportedTriple(triple)) {
        return diag.reject("不支持的架构契约: {s}", .{triple});
    }
    const cpu = util.getStr(manifest, "cpu") orelse
        return diag.reject("manifest cpu 必须是 1..64 字符串", .{});
    if (cpu.len < 1 or cpu.len > 64) {
        return diag.reject("manifest cpu 必须是 1..64 字符串", .{});
    }
    if (!cpuCharsetOk(cpu)) {
        return diag.reject("manifest cpu 含非法字符: '{s}'", .{cpu});
    }
    const zig_version = util.getStr(manifest, "zigVersion") orelse "";
    if (!util.eql(zig_version, "0.17.1")) {
        return diag.reject("manifest 工具链 '{s}' != '0.17.1'", .{zig_version});
    }
    const optimize = util.getStr(manifest, "optimize") orelse "";
    if (!util.eql(optimize, "ReleaseSafe")) {
        return diag.reject("manifest optimize 必须是 ReleaseSafe", .{});
    }
    const linkage = util.getStr(manifest, "linkage") orelse "";
    if (!util.eql(linkage, "static")) {
        return diag.reject("manifest linkage 必须是 static", .{});
    }
    const source_sha = util.getStr(manifest, "sourceSha256") orelse "";
    if (!isHexSha256(source_sha)) {
        return diag.reject("manifest sourceSha256 必须是 64 位小写十六进制", .{});
    }
    const commit = util.getStr(manifest, "buildCommit") orelse
        return diag.reject("manifest buildCommit 必须为空或完整 40 位小写提交哈希（不接受短前缀）", .{});
    if (commit.len != 0 and !isHexCommit(commit)) {
        return diag.reject("manifest buildCommit 必须为空或完整 40 位小写提交哈希（不接受短前缀）", .{});
    }
    const files_value = util.get(manifest, "files").?;
    if (!util.isArr(files_value) or files_value.array.items.len == 0) {
        return diag.reject("manifest files 必须是非空列表", .{});
    }

    var entries = std.array_list.Managed(Entry).init(alloc);
    var seen = std.StringHashMap(void).init(alloc);
    for (files_value.array.items) |item| {
        if (!util.isObj(item)) return diag.reject("manifest files 条目必须是对象", .{});
        var entry_unknown = std.array_list.Managed([]const u8).init(alloc);
        var entry_missing = std.array_list.Managed([]const u8).init(alloc);
        const entry_key_count = objectKeyCount(item);
        var entry_index: usize = 0;
        while (entry_index < entry_key_count) : (entry_index += 1) {
            const key = objectKeyAt(item, entry_index);
            if (!inList(&ENTRY_KEYS, key)) entry_unknown.append(key) catch return Failure.OutOfMemory;
        }
        for (ENTRY_KEYS) |key| {
            if (!objectHas(item, key)) entry_missing.append(key) catch return Failure.OutOfMemory;
        }
        if (entry_unknown.items.len != 0 or entry_missing.items.len != 0) {
            const listed = try sortedNameList(alloc, &ENTRY_KEYS);
            return diag.reject("manifest files 条目字段必须恰好是 {s}", .{listed});
        }
        const name_value = util.get(item, "name").?;
        const name = util.getStr(item, "name");
        if (name == null or !inList(&PRODUCTION_ENTRYPOINTS, name.?)) {
            return diag.reject("manifest 含非白名单入口: {s}", .{valueRepr(alloc, name_value)});
        }
        if (seen.contains(name.?)) {
            return diag.reject("manifest 入口重复: {s}", .{name.?});
        }
        seen.put(name.?, {}) catch return Failure.OutOfMemory;
        const bytes_value = util.get(item, "bytes").?;
        if (!util.isInt(bytes_value) or bytes_value.integer <= 0 or bytes_value.integer > MAX_BINARY_BYTES) {
            return diag.reject("{s}: manifest bytes 非法: {s}", .{ name.?, valueRepr(alloc, bytes_value) });
        }
        const sha = util.getStr(item, "sha256") orelse "";
        if (!isHexSha256(sha)) {
            return diag.reject("{s}: manifest sha256 必须是 64 位小写十六进制", .{name.?});
        }
        entries.append(.{
            .name = name.?,
            .bytes = @intCast(bytes_value.integer),
            .sha256 = sha,
        }) catch return Failure.OutOfMemory;
    }

    var absent = std.array_list.Managed([]const u8).init(alloc);
    for (PRODUCTION_ENTRYPOINTS) |required| {
        if (!seen.contains(required)) absent.append(required) catch return Failure.OutOfMemory;
    }
    if (absent.items.len != 0) {
        const listed = try sortedNameList(alloc, absent.items);
        return diag.reject("manifest 缺少必要入口: {s}", .{listed});
    }
    var extra = std.array_list.Managed([]const u8).init(alloc);
    for (entries.items) |entry| {
        if (!inList(&PRODUCTION_ENTRYPOINTS, entry.name)) extra.append(entry.name) catch return Failure.OutOfMemory;
    }
    if (extra.items.len != 0) {
        const listed = try sortedNameList(alloc, extra.items);
        return diag.reject("manifest 含非生产入口: {s}", .{listed});
    }

    const sorted = entries.toOwnedSlice() catch return Failure.OutOfMemory;
    std.mem.sort(Entry, sorted, {}, struct {
        fn lt(_: void, a: Entry, b: Entry) bool {
            return std.mem.lessThan(u8, a.name, b.name);
        }
    }.lt);
    return sorted;
}

// ----------------------------------------------------------------------- ELF

fn elfTarget(triple: []const u8) ?struct { class: u8, machine: u16 } {
    if (util.eql(triple, "x86_64-linux-musl")) return .{ .class = 2, .machine = 62 };
    if (util.eql(triple, "aarch64-linux-musl")) return .{ .class = 2, .machine = 183 };
    if (util.eql(triple, "arm-linux-musleabihf")) return .{ .class = 1, .machine = 40 };
    return null;
}

fn u16At(raw: []const u8, offset: usize) u16 {
    return std.mem.readInt(u16, raw[offset..][0..2], .little);
}

fn u32At(raw: []const u8, offset: usize) u32 {
    return std.mem.readInt(u32, raw[offset..][0..4], .little);
}

fn u64At(raw: []const u8, offset: usize) u64 {
    return std.mem.readInt(u64, raw[offset..][0..8], .little);
}

/// Prove the real ELF identity instead of trusting the manifest's self-report.
pub fn elfIdentity(diag: *Diag, raw: []const u8, triple: []const u8, name: []const u8) Failure!void {
    const want = elfTarget(triple) orelse return diag.reject("{s}: 不支持的架构契约 {s}", .{ name, triple });
    if (raw.len < 52) return diag.reject("{s}: 文件过小，不是有效 ELF", .{name});
    if (!std.mem.eql(u8, raw[0..4], "\x7fELF")) return diag.reject("{s}: 缺少 ELF magic", .{name});
    if (raw[4] != want.class) return diag.reject("{s}: ELF class {d} != {d}", .{ name, raw[4], want.class });
    if (raw[5] != 1) {
        return diag.reject("{s}: 必须是小端 ELF（data={d}），不是 {s} 契约", .{ name, raw[5], triple });
    }
    if (raw[6] != 1) return diag.reject("{s}: ELF ident version 非法", .{name});
    const e_type = u16At(raw, 16);
    const e_machine = u16At(raw, 18);
    const e_version = u32At(raw, 20);
    if (e_machine != want.machine) {
        return diag.reject("{s}: ELF machine {d} != {d}（{s}）", .{ name, e_machine, want.machine, triple });
    }
    if (e_type != ET_EXEC and e_type != ET_DYN) {
        return diag.reject("{s}: ELF type {d} 不是可执行类型", .{ name, e_type });
    }
    if (e_version != 1) return diag.reject("{s}: ELF version 非法", .{name});

    var e_phoff: u64 = 0;
    var e_flags: u32 = 0;
    var e_ehsize: u16 = 0;
    var e_phentsize: u16 = 0;
    var e_phnum: u16 = 0;
    var want_ehsize: u16 = 0;
    var want_phentsize: u16 = 0;
    if (want.class == 2) {
        // A 52-byte ELF64 header cannot describe a program header table; the
        // Python oracle would raise struct.error here. Reject it instead of
        // installing a truncated payload.
        if (raw.len < 64) return diag.reject("{s}: ELF header 被截断（{d} < 64 字节）", .{ name, raw.len });
        e_phoff = u64At(raw, 32);
        e_flags = u32At(raw, 48);
        e_ehsize = u16At(raw, 52);
        e_phentsize = u16At(raw, 54);
        e_phnum = u16At(raw, 56);
        want_ehsize = 64;
        want_phentsize = 56;
    } else {
        e_phoff = u32At(raw, 28);
        e_flags = u32At(raw, 36);
        e_ehsize = u16At(raw, 40);
        e_phentsize = u16At(raw, 42);
        e_phnum = u16At(raw, 44);
        want_ehsize = 52;
        want_phentsize = 32;
    }
    if (e_ehsize != want_ehsize) {
        return diag.reject("{s}: ELF header 大小 {d} != {d}", .{ name, e_ehsize, want_ehsize });
    }
    if (want.machine == 40 and (e_flags & EF_ARM_ABI_FLOAT_HARD) == 0) {
        return diag.reject("{s}: ARM 产物不是 hard-float ABI（flags=0x{x}）", .{ name, e_flags });
    }
    if (e_phnum == 0 or e_phentsize != want_phentsize) {
        return diag.reject("{s}: program header 表非法（num={d} size={d}）", .{ name, e_phnum, e_phentsize });
    }
    const header_size: u64 = if (want.class == 1) 52 else 64;
    if (e_phoff < header_size) {
        return diag.reject("{s}: program header 偏移落在 ELF header 内", .{name});
    }
    const table_end = e_phoff + @as(u64, e_phnum) * @as(u64, e_phentsize);
    if (table_end > raw.len) {
        return diag.reject("{s}: program header 表越界（文件被截断）", .{name});
    }
    var loads: usize = 0;
    var index: usize = 0;
    while (index < e_phnum) : (index += 1) {
        const offset: usize = @intCast(e_phoff + index * want_phentsize);
        const p_type = u32At(raw, offset);
        if (p_type == PT_INTERP) return diag.reject("{s}: 含 PT_INTERP，不是静态链接产物", .{name});
        if (p_type == PT_DYNAMIC) {
            return diag.reject("{s}: 含 PT_DYNAMIC，动态链接产物不允许作为原生载荷", .{name});
        }
        if (p_type == PT_LOAD) loads += 1;
    }
    if (loads == 0) return diag.reject("{s}: 没有 PT_LOAD 段，不是可执行 ELF", .{name});
}

// ------------------------------------------------------------- native payload

pub const NativeOptions = struct {
    root: []const u8,
    triple: []const u8,
    dest: ?[]const u8 = null,
    record_path: ?[]const u8 = null,
    expect_commit: []const u8 = "",
    expect_source_sha: []const u8 = "",
};

/// Verify (and optionally stage) a native payload directory. Equivalent to
/// Python's `stage()` followed by writing the record file.
pub fn nativePayload(alloc: Allocator, diag: *Diag, opts: NativeOptions) Failure!Record {
    const root_stat = fsutil.statNoFollow(opts.root) catch |err| {
        return diag.reject("{s}: 原生载荷目录不可访问（{s}）", .{ opts.root, fsReason(err) });
    };
    if (!isDir(root_stat.mode)) {
        return diag.reject("{s}: 原生载荷根不是目录（拒绝符号链接/普通文件）", .{opts.root});
    }
    const manifest_path = std.fmt.allocPrint(alloc, "{s}/manifest.json", .{opts.root}) catch
        return Failure.OutOfMemory;
    const manifest = try loadJsonObject(alloc, diag, manifest_path, MAX_MANIFEST_BYTES, "manifest");
    const entries = try validateManifest(alloc, diag, manifest, opts.triple);

    if (opts.expect_commit.len != 0) {
        if (!isHexCommit(opts.expect_commit)) {
            return diag.reject("期望构建提交必须是完整 40 位哈希", .{});
        }
        const commit = util.getStr(manifest, "buildCommit") orelse "";
        if (!util.eql(commit, opts.expect_commit)) {
            return diag.reject("manifest buildCommit '{s}' 与期望 '{s}' 不完全一致", .{ commit, opts.expect_commit });
        }
    }
    if (opts.expect_source_sha.len != 0) {
        const source = util.getStr(manifest, "sourceSha256") orelse "";
        if (!util.eql(source, opts.expect_source_sha)) {
            return diag.reject("manifest sourceSha256 与期望的源码闭包摘要不一致", .{});
        }
    }

    const bin_dir = std.fmt.allocPrint(alloc, "{s}/bin", .{opts.root}) catch return Failure.OutOfMemory;
    const bin_stat = fsutil.statNoFollow(bin_dir) catch |err| {
        return diag.reject("{s}: bin 目录不可访问（{s}）", .{ bin_dir, fsReason(err) });
    };
    if (!isDir(bin_stat.mode)) return diag.reject("{s}: bin 不是目录", .{bin_dir});

    if (opts.dest) |dest| {
        fsutil.mkdirp(dest) catch |err| {
            return diag.reject("{s}: 无法创建暂存目录（{s}）", .{ dest, fsReason(err) });
        };
        const dest_stat = fsutil.statNoFollow(dest) catch |err| {
            return diag.reject("{s}: 暂存目标不可访问（{s}）", .{ dest, fsReason(err) });
        };
        if (!isDir(dest_stat.mode)) return diag.reject("{s}: 暂存目标不是目录", .{dest});
    }

    var installed = std.array_list.Managed(Record.Installed).init(alloc);
    for (entries) |entry| {
        const path = std.fmt.allocPrint(alloc, "{s}/{s}", .{ bin_dir, entry.name }) catch
            return Failure.OutOfMemory;
        const raw = try readRegular(alloc, diag, path, MAX_BINARY_BYTES);
        if (raw.len != entry.bytes) {
            return diag.reject("{s}: 实际大小 {d} != manifest {d}", .{ entry.name, raw.len, entry.bytes });
        }
        const digest = util.sha256Hex(raw);
        if (!util.eql(&digest, entry.sha256)) {
            return diag.reject("{s}: SHA-256 与 manifest 不一致", .{entry.name});
        }
        try elfIdentity(diag, raw, opts.triple, entry.name);
        if (opts.dest) |dest| {
            const target = std.fmt.allocPrint(alloc, "{s}/{s}", .{ dest, entry.name }) catch
                return Failure.OutOfMemory;
            stageFile(target, raw) catch |err| {
                return diag.reject("{s}: 无法写入暂存文件（{s}）", .{ target, fsReason(err) });
            };
        }
        installed.append(.{ .name = entry.name, .bytes = raw.len, .sha256 = digest }) catch
            return Failure.OutOfMemory;
    }

    const record = Record{
        .target = opts.triple,
        .cpu = util.getStr(manifest, "cpu") orelse "",
        .zig_version = util.getStr(manifest, "zigVersion") orelse "",
        .optimize = util.getStr(manifest, "optimize") orelse "",
        .linkage = util.getStr(manifest, "linkage") orelse "",
        .build_commit = util.getStr(manifest, "buildCommit") orelse "",
        .source_sha256 = util.getStr(manifest, "sourceSha256") orelse "",
        .files = installed.toOwnedSlice() catch return Failure.OutOfMemory,
    };
    if (opts.record_path) |path| {
        try writeRecord(alloc, diag, path, record);
    }
    return record;
}

fn stageFile(target: []const u8, raw: []const u8) !void {
    const f = try fsutil.createNoFollow(target, 0o755, true);
    defer f.close();
    f.setMode(0o755);
    try f.writeAll(raw);
    try f.sync();
}

pub fn writeRecord(alloc: Allocator, diag: *Diag, path: []const u8, record: Record) Failure!void {
    const value = record.toValue(alloc) catch return Failure.OutOfMemory;
    const body = util.prettyAlloc(alloc, value) catch return Failure.OutOfMemory;
    const with_nl = std.fmt.allocPrint(alloc, "{s}\n", .{body}) catch return Failure.OutOfMemory;
    fsutil.writeAtomic(path, with_nl, 0o644) catch |err| {
        return diag.reject("{s}: 无法写入记录文件（{s}）", .{ path, fsReason(err) });
    };
}

// ------------------------------------------------------------------- bundle

const NATIVE_META = [_][]const u8{ "manifest.json", "SHA256SUMS" };
const BUNDLE_EXCLUDE = [_][]const u8{"rill_xray_agent_bootstrap.sh"};

/// Reader over a file descriptor for the streaming gzip decoder. Zig 0.17's
/// `std.Io.Reader` is the only decoder input contract left, and a synchronous
/// daemon has no `Io` instance, so the descriptor is bridged here.
const SourceReader = struct {
    reader: std.Io.Reader,
    fd: fsutil.Fd,
    buf: [64 * 1024]u8,

    fn init(fd: fsutil.Fd, self: *SourceReader) void {
        self.fd = fd;
        self.reader = .{
            .vtable = &.{ .stream = streamFn },
            .buffer = &self.buf,
            .seek = 0,
            .end = 0,
        };
    }

    fn streamFn(r: *std.Io.Reader, w: *std.Io.Writer, limit: std.Io.Limit) std.Io.Reader.StreamError!usize {
        const self: *SourceReader = @fieldParentPtr("reader", r);
        var scratch: [64 * 1024]u8 = undefined;
        const want = limit.minInt(scratch.len);
        if (want == 0) return error.EndOfStream;
        const n = self.fd.read(scratch[0..want]) catch return error.ReadFailed;
        if (n == 0) return error.EndOfStream;
        w.writeAll(scratch[0..n]) catch return error.WriteFailed;
        return n;
    }
};

fn trimNul(field: []const u8) []const u8 {
    var end = field.len;
    while (end > 0 and field[end - 1] == 0) end -= 1;
    return field[0..end];
}

fn fieldOctal(field: []const u8) ?u64 {
    if (field.len == 0) return null;
    if ((field[0] & 0x80) != 0) {
        var value: u64 = field[0] & 0x7f;
        for (field[1..]) |byte| {
            if (value > (std.math.maxInt(u64) >> 8)) return null;
            value = (value << 8) | byte;
        }
        return value;
    }
    var end = field.len;
    while (end > 0 and (field[end - 1] == 0 or field[end - 1] == ' ')) end -= 1;
    var value: u64 = 0;
    for (field[0..end]) |byte| {
        if (byte == ' ') continue;
        if (byte < '0' or byte > '7') return null;
        value = value * 8 + (byte - '0');
    }
    return value;
}

fn headerChecksumOk(header: *const [512]u8) bool {
    const stored = fieldOctal(header[148..156]) orelse return false;
    var unsigned: u64 = 0;
    var signed: i64 = 0;
    for (header, 0..) |byte, index| {
        const value: u8 = if (index >= 148 and index < 156) ' ' else byte;
        unsigned += value;
        signed += @as(i8, @bitCast(value));
    }
    if (stored == unsigned) return true;
    return @as(i64, @intCast(@min(stored, @as(u64, std.math.maxInt(i64))))) == signed;
}

const TarState = struct {
    alloc: Allocator,
    diag: *Diag,
    reader: *std.Io.Reader,
    seen: std.StringHashMap(void),
    long_name: ?[]const u8 = null,
    pax_name: ?[]const u8 = null,
    pax_size: ?u64 = null,
    members: usize = 0,
    native_manifest: bool = false,

    fn run(self: *TarState) Failure!void {
        var block: [512]u8 = undefined;
        while (true) {
            const got = self.reader.readSliceShort(&block) catch {
                return self.diag.reject("bundle 解压失败（gzip 数据损坏或不完整）", .{});
            };
            if (got == 0) return;
            if (got < block.len) {
                return self.diag.reject("bundle tar 头被截断（{d}/512 字节）", .{got});
            }
            var zeroed = true;
            for (block) |byte| {
                if (byte != 0) {
                    zeroed = false;
                    break;
                }
            }
            if (zeroed) return;
            try self.header(&block);
        }
    }

    fn readData(self: *TarState, size: u64) Failure![]const u8 {
        if (size > 64 * 1024) return self.diag.reject("tar 扩展头过大（{d} 字节）", .{size});
        const len: usize = @intCast(size);
        const data = self.reader.readAllocAll(self.alloc, len) catch {
            return self.diag.reject("bundle tar 成员内容被截断", .{});
        };
        try self.skipPadding(size);
        return data;
    }

    fn skipAll(self: *TarState, size: u64) Failure!void {
        const padded = (size + 511) & ~@as(u64, 511);
        self.reader.discardAll64(padded) catch {
            return self.diag.reject("bundle tar 成员内容被截断", .{});
        };
    }

    fn skipPadding(self: *TarState, size: u64) Failure!void {
        const padded = (size + 511) & ~@as(u64, 511);
        if (padded == size) return;
        self.reader.discardAll64(padded - size) catch {
            return self.diag.reject("bundle tar 成员内容被截断", .{});
        };
    }

    fn header(self: *TarState, block: *const [512]u8) Failure!void {
        const raw_name = trimNul(block[0..100]);
        if (!headerChecksumOk(block)) {
            return self.diag.reject("bundle tar 头校验和非法: {s}", .{raw_name});
        }
        const typeflag = block[156];
        const header_size = fieldOctal(block[124..136]) orelse {
            return self.diag.reject("bundle tar 头 size 字段非法: {s}", .{raw_name});
        };
        switch (typeflag) {
            // GNU long name / long link and pax extended headers describe the
            // NEXT entry; they are archive metadata, not members.
            'L' => {
                const data = try self.readData(header_size);
                self.long_name = trimNul(data);
                return;
            },
            'K' => {
                _ = try self.readData(header_size);
                return;
            },
            'x' => {
                const data = try self.readData(header_size);
                self.parsePax(data);
                return;
            },
            'g' => {
                _ = try self.readData(header_size);
                return;
            },
            else => {},
        }

        var name: []const u8 = raw_name;
        const prefix = trimNul(block[345..500]);
        if (prefix.len != 0 and name.len != 0) {
            name = std.fmt.allocPrint(self.alloc, "{s}/{s}", .{ prefix, name }) catch
                return Failure.OutOfMemory;
        }
        if (self.pax_name) |value| {
            name = value;
            self.pax_name = null;
        }
        if (self.long_name) |value| {
            name = value;
            self.long_name = null;
        }
        var size = header_size;
        if (self.pax_size) |value| {
            size = value;
            self.pax_size = null;
        }
        // The header block buffer is reused for the next member, so the name
        // must be copied before it is recorded in the duplicate map.
        name = self.alloc.dupe(u8, name) catch return Failure.OutOfMemory;

        switch (typeflag) {
            '0', 0, '7' => {},
            '5' => return self.diag.reject("bundle 含目录成员（只允许普通文件）: {s}", .{name}),
            '2' => return self.diag.reject("bundle 含符号链接成员: {s}", .{name}),
            '1' => return self.diag.reject("bundle 含硬链接成员: {s}", .{name}),
            '3', '4' => return self.diag.reject("bundle 含设备成员: {s}", .{name}),
            '6' => return self.diag.reject("bundle 含 FIFO 成员: {s}", .{name}),
            else => {
                return self.diag.reject("bundle 含不支持的文件类型成员（type=0x{x}）: {s}", .{ typeflag, name });
            },
        }

        try self.checkMember(name);
        if (self.seen.contains(name)) {
            return self.diag.reject("bundle 成员重复: {s}", .{name});
        }
        self.seen.put(name, {}) catch return Failure.OutOfMemory;
        self.members += 1;
        try self.skipAll(size);
    }

    fn parsePax(self: *TarState, data: []const u8) void {
        var offset: usize = 0;
        while (offset < data.len) {
            const space = std.mem.indexOfScalarPos(u8, data, offset, ' ') orelse return;
            const length = std.fmt.parseInt(usize, data[offset..space], 10) catch return;
            if (length == 0 or offset + length > data.len) return;
            const record = std.mem.trimEnd(u8, data[space + 1 .. offset + length], "\n");
            if (std.mem.startsWith(u8, record, "path=")) {
                self.pax_name = record["path=".len..];
            } else if (std.mem.startsWith(u8, record, "size=")) {
                self.pax_size = std.fmt.parseInt(u64, record["size=".len..], 10) catch null;
            }
            offset += length;
        }
    }

    fn checkMember(self: *TarState, name: []const u8) Failure!void {
        if (name.len == 0) return self.diag.reject("bundle 含空成员名", .{});
        if (name[0] == '/') return self.diag.reject("bundle 成员路径是绝对路径: {s}", .{name});
        var components: usize = 0;
        var first: []const u8 = "";
        var parts = std.mem.splitScalar(u8, name, '/');
        while (parts.next()) |part| {
            if (part.len == 0) return self.diag.reject("bundle 成员路径含空组件: {s}", .{name});
            if (std.mem.eql(u8, part, "..")) return self.diag.reject("bundle 成员路径含 '..': {s}", .{name});
            if (std.mem.eql(u8, part, ".")) return self.diag.reject("bundle 成员路径含 '.': {s}", .{name});
            if (components == 0) first = part;
            components += 1;
        }
        if (components < 2) {
            return self.diag.reject("bundle 含白名单外成员: {s}", .{name});
        }
        if (util.eql(first, "rill_payload") or util.eql(first, "systemd")) return;
        if (util.eql(first, "scripts")) {
            const base = std.fs.path.basename(name);
            for (BUNDLE_EXCLUDE) |excluded| {
                if (util.eql(base, excluded)) {
                    return self.diag.reject("bundle 含被排除的成员: {s}", .{name});
                }
            }
            return;
        }
        if (!util.eql(first, "assets")) {
            return self.diag.reject(
                "bundle 含未知顶层成员: {s}（只允许 rill_payload/ scripts/ systemd/ assets/zig/<triple>/）",
                .{name},
            );
        }
        var it = std.mem.splitScalar(u8, name, '/');
        _ = it.next(); // assets
        const second = it.next() orelse return self.diag.reject("bundle 含白名单外成员: {s}", .{name});
        if (!util.eql(second, "zig")) {
            return self.diag.reject(
                "bundle 含未知顶层成员: {s}（只允许 rill_payload/ scripts/ systemd/ assets/zig/<triple>/）",
                .{name},
            );
        }
        const triple = it.next() orelse return self.diag.reject("bundle 含白名单外成员: {s}", .{name});
        if (!isSupportedTriple(triple)) {
            return self.diag.reject("bundle 含不支持的架构载荷: {s}", .{name});
        }
        var rest = std.array_list.Managed(u8).init(self.alloc);
        while (it.next()) |part| {
            if (rest.items.len != 0) rest.append('/') catch return Failure.OutOfMemory;
            rest.appendSlice(part) catch return Failure.OutOfMemory;
        }
        const rel = rest.items;
        for (NATIVE_META) |meta| {
            if (util.eql(rel, meta)) {
                if (util.eql(meta, "manifest.json")) self.native_manifest = true;
                return;
            }
        }
        for (PRODUCTION_ENTRYPOINTS) |entry| {
            if (rel.len == "bin/".len + entry.len and
                std.mem.startsWith(u8, rel, "bin/") and
                std.mem.eql(u8, rel["bin/".len..], entry))
            {
                return;
            }
        }
        return self.diag.reject("bundle 含白名单外的原生载荷成员: {s}", .{name});
    }
};

/// Verify a canonical bundle (gzip+tar) without extracting anything to disk.
/// Returns the number of members seen.
pub fn bundle(alloc: Allocator, diag: *Diag, path: []const u8) Failure!usize {
    const stat = fsutil.statNoFollow(path) catch |err| {
        return diag.reject("{s}: bundle 不可访问（{s}）", .{ path, fsReason(err) });
    };
    if (!isReg(stat.mode)) {
        return diag.reject("{s}: bundle 不是普通文件（拒绝符号链接/目录）", .{path});
    }
    const f = fsutil.openReadNoFollow(path) catch |err| {
        return diag.reject("{s}: 无法安全打开（{s}）", .{ path, fsReason(err) });
    };
    defer f.close();

    var source: SourceReader = undefined;
    SourceReader.init(f, &source);
    var window: [std.compress.flate.max_window_len]u8 = undefined;
    var decoder = std.compress.flate.Decompress.init(&source.reader, .gzip, &window);
    var state = TarState{
        .alloc = alloc,
        .diag = diag,
        .reader = &decoder.reader,
        .seen = std.StringHashMap(void).init(alloc),
    };
    try state.run();
    if (!state.native_manifest) {
        return diag.reject("bundle 缺少原生载荷 manifest: assets/zig/<triple>/manifest.json", .{});
    }
    return state.members;
}

// -------------------------------------------------------- config / release

const CONFIG_MODES = [_][]const u8{ "normal", "observe-only", "safe-disabled" };

/// Committed config defaults must keep every privileged capability closed.
pub fn config(alloc: Allocator, diag: *Diag, path: []const u8) Failure!void {
    const data = try loadJsonObject(alloc, diag, path, MAX_DOCUMENT_BYTES, "config");
    const assist = util.getBool(data, "routeAssistEnabled") orelse
        return diag.reject("{s}: routeAssistEnabled 必须是布尔 false", .{path});
    if (assist) return diag.reject("{s}: routeAssistEnabled 必须是 false", .{path});
    const bounded = util.getBool(data, "boundedAutoAllowed") orelse
        return diag.reject("{s}: boundedAutoAllowed 必须是布尔 false", .{path});
    if (bounded) return diag.reject("{s}: boundedAutoAllowed 必须是 false", .{path});
    const mode = util.getStr(data, "mode") orelse
        return diag.reject("{s}: mode 必须是 normal/observe-only/safe-disabled 之一", .{path});
    if (!inList(&CONFIG_MODES, mode)) {
        return diag.reject("{s}: mode '{s}' 不在 normal/observe-only/safe-disabled 之内", .{ path, mode });
    }
}

/// Released capabilities must report `supported: true, released: false`.
pub fn release(alloc: Allocator, diag: *Diag, path: []const u8) Failure!void {
    const data = try loadJsonObject(alloc, diag, path, MAX_DOCUMENT_BYTES, "release capabilities");
    const schema = util.get(data, "schemaVersion") orelse
        return diag.reject("{s}: 缺少 schemaVersion", .{path});
    if (!util.isInt(schema) or schema.integer != 1) {
        return diag.reject("{s}: schemaVersion 必须是整数 1", .{path});
    }
    const features = util.get(data, "features") orelse
        return diag.reject("{s}: 缺少 features", .{path});
    if (!util.isObj(features)) return diag.reject("{s}: features 必须是对象", .{path});
    for ([_][]const u8{ "routeAssist", "boundedAuto" }) |name| {
        const feature = util.get(features, name) orelse
            return diag.reject("{s}: 缺少 features.{s}", .{ path, name });
        if (!util.isObj(feature)) return diag.reject("{s}: features.{s} 必须是对象", .{ path, name });
        const supported = util.getBool(feature, "supported") orelse
            return diag.reject("{s}: features.{s}.supported 必须是 true", .{ path, name });
        if (!supported) {
            return diag.reject("{s}: features.{s}.supported 必须是 true", .{ path, name });
        }
        const released = util.getBool(feature, "released") orelse
            return diag.reject("{s}: features.{s}.released 必须是 false", .{ path, name });
        if (released) {
            return diag.reject("{s}: features.{s}.released 必须是 false", .{ path, name });
        }
    }
}

// -------------------------------------------------------- implementation.json

pub const ImplementationOptions = struct {
    out: []const u8,
    triple: []const u8,
    implementation: []const u8 = "zig",
    build_commit: []const u8 = "",
    source_sha256: []const u8 = "",
    explicit: bool = false,
    reason: ?[]const u8 = null,
};

pub const PYTHON_DEFAULT_REASON = "operator selected the complete Python implementation";

pub fn implementationValue(alloc: Allocator, diag: *Diag, opts: ImplementationOptions) Failure!util.Value {
    const is_zig = util.eql(opts.implementation, "zig");
    if (!is_zig and !util.eql(opts.implementation, "python")) {
        return diag.reject("implementation 只能是 zig 或 python（收到 '{s}'）", .{opts.implementation});
    }
    if (!isSupportedTriple(opts.triple)) {
        return diag.reject("不支持的架构契约: {s}", .{opts.triple});
    }
    if (opts.build_commit.len != 0 and !isHexCommit(opts.build_commit)) {
        return diag.reject("buildCommit 必须是完整 40 位小写提交哈希（不接受短前缀）", .{});
    }
    if (opts.source_sha256.len != 0 and !isHexSha256(opts.source_sha256)) {
        return diag.reject("sourceSha256 必须是 64 位小写十六进制", .{});
    }
    var obj = util.objAlloc(alloc);
    util.putInt(&obj, "schemaVersion", 1) catch return Failure.OutOfMemory;
    util.putStr(&obj, "implementation", opts.implementation) catch return Failure.OutOfMemory;
    if (is_zig) {
        util.putStr(&obj, "target", opts.triple) catch return Failure.OutOfMemory;
        util.putStr(&obj, "buildCommit", opts.build_commit) catch return Failure.OutOfMemory;
        if (opts.source_sha256.len != 0) {
            util.putStr(&obj, "sourceSha256", opts.source_sha256) catch return Failure.OutOfMemory;
        }
    }
    util.putBool(&obj, "explicit", opts.explicit) catch return Failure.OutOfMemory;
    if (!is_zig) {
        util.putStr(&obj, "reason", opts.reason orelse PYTHON_DEFAULT_REASON) catch
            return Failure.OutOfMemory;
    }
    return obj;
}

/// Write the implementation record (0644, atomic rename).
pub fn writeImplementation(alloc: Allocator, diag: *Diag, opts: ImplementationOptions) Failure!void {
    const value = try implementationValue(alloc, diag, opts);
    const body = util.prettyAlloc(alloc, value) catch return Failure.OutOfMemory;
    const with_nl = std.fmt.allocPrint(alloc, "{s}\n", .{body}) catch return Failure.OutOfMemory;
    fsutil.writeAtomic(opts.out, with_nl, 0o644) catch |err| {
        return diag.reject("{s}: 无法写入 implementation 记录（{s}）", .{ opts.out, fsReason(err) });
    };
}

// ------------------------------------------------------------------- tests

const testing = std.testing;

const SHA_AA = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
const COMMIT_BB = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb";

const TestEnv = struct {
    arena_state: *std.heap.ArenaAllocator,
    arena: Allocator,
    root: []const u8,
    prev_scratch: ?Allocator,

    /// The arena lives on the heap so the allocator handle returned to the test
    /// keeps pointing at it after `init` returns.
    fn init(tag: []const u8) !TestEnv {
        const state = try testing.allocator.create(std.heap.ArenaAllocator);
        errdefer testing.allocator.destroy(state);
        state.* = std.heap.ArenaAllocator.init(testing.allocator);
        const arena = state.allocator();
        const prev = util.setScratch(arena);
        const root = try util.testTmpDir(arena, tag);
        return .{ .arena_state = state, .arena = arena, .root = root, .prev_scratch = prev };
    }

    fn deinit(self: *TestEnv) void {
        _ = util.setScratch(self.prev_scratch);
        fsutil.removeTree(self.root) catch {};
        self.arena_state.deinit();
        testing.allocator.destroy(self.arena_state);
    }

    fn diag(self: *TestEnv) Diag {
        return Diag.init(self.arena);
    }
};

/// Minimal synthetic ELF that satisfies the identity checks: one PT_LOAD
/// program header, statically "linked" (no PT_INTERP/PT_DYNAMIC).
fn elfFixture(alloc: Allocator, class: u8, machine: u16, first_ph_type: u32) ![]u8 {
    const header_len: usize = if (class == 2) 64 else 52;
    const ph_len: usize = if (class == 2) 56 else 32;
    const total = header_len + ph_len;
    const buf = try alloc.alloc(u8, total);
    @memset(buf, 0);
    buf[0] = 0x7f;
    buf[1] = 'E';
    buf[2] = 'L';
    buf[3] = 'F';
    buf[4] = class;
    buf[5] = 1; // little endian
    buf[6] = 1; // EV_CURRENT
    std.mem.writeInt(u16, buf[16..][0..2], 2, .little); // ET_EXEC
    std.mem.writeInt(u16, buf[18..][0..2], machine, .little);
    std.mem.writeInt(u32, buf[20..][0..4], 1, .little);
    if (class == 2) {
        std.mem.writeInt(u64, buf[32..][0..8], 64, .little); // e_phoff
        std.mem.writeInt(u16, buf[52..][0..2], 64, .little); // e_ehsize
        std.mem.writeInt(u16, buf[54..][0..2], 56, .little); // e_phentsize
        std.mem.writeInt(u16, buf[56..][0..2], 1, .little); // e_phnum
    } else {
        std.mem.writeInt(u32, buf[28..][0..4], 52, .little);
        std.mem.writeInt(u16, buf[40..][0..2], 52, .little);
        std.mem.writeInt(u16, buf[42..][0..2], 32, .little);
        std.mem.writeInt(u16, buf[44..][0..2], 1, .little);
    }
    std.mem.writeInt(u32, buf[header_len..][0..4], first_ph_type, .little);
    return buf;
}

const Fixture = struct {
    triple: []const u8 = "x86_64-linux-musl",
    elf: []const u8,
    cpu: []const u8 = "baseline",
    zig_version: []const u8 = "0.17.1",
    optimize: []const u8 = "ReleaseSafe",
    linkage: []const u8 = "static",
    build_commit: []const u8 = "",
    source_sha: []const u8 = SHA_AA,
    drop_key: []const u8 = "",
    extra_manifest: []const u8 = "",
    extra_entry: []const u8 = "",
    entry_override: ?[]const u8 = null,
    skip_entry: []const u8 = "",
    /// Give every entrypoint its own bytes so record digests can be told apart.
    distinct: bool = false,
};

fn writeFixture(env: *TestEnv, fixture: Fixture) !void {
    const alloc = env.arena;
    const bin_dir = try std.fmt.allocPrint(alloc, "{s}/bin", .{env.root});
    try fsutil.mkdirp(bin_dir);
    var files_json = std.array_list.Managed(u8).init(alloc);
    var overridden = std.array_list.Managed(u8).init(alloc);
    {
        try overridden.append('[');
        var first = true;
        for (PRODUCTION_ENTRYPOINTS) |name| {
            if (util.eql(name, fixture.skip_entry)) continue;
            const path = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ bin_dir, name });
            const content = if (fixture.distinct)
                try std.fmt.allocPrint(alloc, "{s}{s}", .{ fixture.elf, name })
            else
                fixture.elf;
            try fsutil.writeAtomic(path, content, 0o755);
            const digest = util.sha256Hex(content);
            if (!first) try overridden.appendSlice(",");
            first = false;
            const piece = try std.fmt.allocPrint(
                alloc,
                "{{\"name\":\"{s}\",\"bytes\":{d},\"sha256\":\"{s}\"}}{s}",
                .{ name, content.len, digest[0..], fixture.extra_entry },
            );
            try overridden.appendSlice(piece);
        }
        try overridden.append(']');
    }
    // Overridden entry JSON still uses the real binaries written above, so the
    // failure under test is the manifest shape and not a missing file.
    try files_json.appendSlice(fixture.entry_override orelse overridden.items);
    var body = std.array_list.Managed(u8).init(alloc);
    const pairs = [_]struct { key: []const u8, value: []u8 }{
        .{ .key = "schemaVersion", .value = try std.fmt.allocPrint(alloc, "1", .{}) },
        .{ .key = "target", .value = try std.fmt.allocPrint(alloc, "\"{s}\"", .{fixture.triple}) },
        .{ .key = "cpu", .value = try std.fmt.allocPrint(alloc, "\"{s}\"", .{fixture.cpu}) },
        .{ .key = "zigVersion", .value = try std.fmt.allocPrint(alloc, "\"{s}\"", .{fixture.zig_version}) },
        .{ .key = "optimize", .value = try std.fmt.allocPrint(alloc, "\"{s}\"", .{fixture.optimize}) },
        .{ .key = "linkage", .value = try std.fmt.allocPrint(alloc, "\"{s}\"", .{fixture.linkage}) },
        .{ .key = "buildCommit", .value = try std.fmt.allocPrint(alloc, "\"{s}\"", .{fixture.build_commit}) },
        .{ .key = "sourceSha256", .value = try std.fmt.allocPrint(alloc, "\"{s}\"", .{fixture.source_sha}) },
        .{ .key = "files", .value = try files_json.toOwnedSlice() },
    };
    try body.appendSlice("{\n");
    var first = true;
    for (pairs) |pair| {
        if (util.eql(pair.key, fixture.drop_key)) continue;
        if (!first) try body.appendSlice(",\n");
        first = false;
        const line = try std.fmt.allocPrint(alloc, "  \"{s}\": {s}", .{ pair.key, pair.value });
        try body.appendSlice(line);
    }
    if (!first and fixture.extra_manifest.len != 0) {
        const extra = try std.fmt.allocPrint(alloc, ",\n{s}", .{fixture.extra_manifest});
        try body.appendSlice(extra);
    }
    try body.appendSlice("\n}\n");
    const manifest_path = try std.fmt.allocPrint(alloc, "{s}/manifest.json", .{env.root});
    try fsutil.writeAtomic(manifest_path, body.items, 0o644);
}

fn expectRejected(env: *TestEnv, opts: NativeOptions, needle: []const u8) !void {
    var diag = env.diag();
    defer diag.deinit();
    const result = nativePayload(env.arena, &diag, opts);
    try testing.expectError(Failure.Rejected, result);
    if (std.mem.indexOf(u8, diag.text(), needle) == null) {
        std.debug.print("expected '{s}' in: {s}\n", .{ needle, diag.text() });
        return error.TestUnexpectedResult;
    }
}

const EntrySpec = struct {
    duplicate: bool = false,
    evil: bool = false,
    break_agent_digest: bool = false,
    bump_agent_bytes: bool = false,
};

fn buildEntries(alloc: Allocator, elf: []const u8, digest: []const u8, spec: EntrySpec) ![]const u8 {
    var out = std.array_list.Managed(u8).init(alloc);
    try out.append('[');
    var first = true;
    for (PRODUCTION_ENTRYPOINTS) |name| {
        if (!first) try out.append(',');
        first = false;
        const is_agent = std.mem.eql(u8, name, "rill-xray-agent-agent");
        const bytes: usize = if (spec.bump_agent_bytes and is_agent) elf.len + 1 else elf.len;
        const sha: []const u8 = if (spec.break_agent_digest and is_agent) SHA_AA else digest;
        try out.appendSlice(try std.fmt.allocPrint(alloc, "{{\"name\":\"{s}\",\"bytes\":{d},\"sha256\":\"{s}\"}}", .{ name, bytes, sha }));
        if (spec.duplicate and is_agent) {
            try out.appendSlice(try std.fmt.allocPrint(alloc, ",{{\"name\":\"{s}\",\"bytes\":{d},\"sha256\":\"{s}\"}}", .{ name, elf.len, digest }));
        }
    }
    if (spec.evil) {
        if (!first) try out.append(',');
        try out.appendSlice(try std.fmt.allocPrint(alloc, "{{\"name\":\"rill-xray-agent-evil\",\"bytes\":{d},\"sha256\":\"{s}\"}}", .{ elf.len, digest }));
    }
    try out.append(']');
    return out.toOwnedSlice();
}

fn baseOptions(env: *TestEnv) NativeOptions {
    return .{ .root = env.root, .triple = "x86_64-linux-musl" };
}

test "native payload accepts a valid manifest and stages the record" {
    var env = try TestEnv.init("native-ok");
    defer env.deinit();
    const elf = try elfFixture(env.arena, 2, 62, PT_LOAD);
    try writeFixture(&env, .{ .elf = elf, .distinct = true });
    const dest = try std.fmt.allocPrint(env.arena, "{s}/stage", .{env.root});
    const record_path = try std.fmt.allocPrint(env.arena, "{s}/implementation.json", .{env.root});
    var opts = baseOptions(&env);
    opts.dest = dest;
    opts.record_path = record_path;
    var diag = env.diag();
    defer diag.deinit();
    const record = try nativePayload(env.arena, &diag, opts);
    try testing.expectEqualStrings("x86_64-linux-musl", record.target);
    try testing.expectEqualStrings("baseline", record.cpu);
    try testing.expectEqual(PRODUCTION_ENTRYPOINTS.len, record.files.len);
    try testing.expectEqualStrings("rill-xray-agent", record.files[0].name);
    var runtime_index: usize = 0;
    for (record.files, 0..) |f, i| {
        if (std.mem.eql(u8, f.name, "rill-xray-agent-runtime")) runtime_index = i;
    }
    const runtime_digest = util.sha256Hex(try std.fmt.allocPrint(env.arena, "{s}{s}", .{ elf, "rill-xray-agent-runtime" }));
    const staged = try std.fmt.allocPrint(env.arena, "{s}/rill-xray-agent-runtime", .{dest});
    const staged_stat = try fsutil.statNoFollow(staged);
    try testing.expectEqual(@as(u64, elf.len + "rill-xray-agent-runtime".len), staged_stat.size);
    try testing.expectEqual(@as(u32, 0o755), staged_stat.mode & 0o777);
    try testing.expectEqualStrings(&runtime_digest, &record.files[runtime_index].sha256);
    const record_bytes = try fsutil.readFileAlloc(env.arena, record_path, 1 << 20);
    try testing.expect(std.mem.indexOf(u8, record_bytes, "\"implementation\": \"zig\"") != null);
    try testing.expect(std.mem.indexOf(u8, record_bytes, "\"libc\": \"musl\"") != null);
    try testing.expect(std.mem.indexOf(u8, record_bytes, "\"sourceSha256\": \"" ++ SHA_AA ++ "\"") != null);
    try testing.expect(std.mem.indexOf(u8, record_bytes, "\"bytes\": ") != null);
    // Each entry must keep its own digest (a shared buffer would collapse them).
    for (PRODUCTION_ENTRYPOINTS) |name| {
        const content = try std.fmt.allocPrint(env.arena, "{s}{s}", .{ elf, name });
        const digest = util.sha256Hex(content);
        const needle = try std.fmt.allocPrint(env.arena, "\"sha256\": \"{s}\"", .{digest[0..]});
        try testing.expect(std.mem.indexOf(u8, record_bytes, needle) != null);
    }
}

test "native payload rejects unknown and missing manifest fields" {
    var env = try TestEnv.init("native-fields");
    defer env.deinit();
    const elf = try elfFixture(env.arena, 2, 62, PT_LOAD);
    try writeFixture(&env, .{ .elf = elf, .extra_manifest = "  \"unexpected\": 1" });
    try expectRejected(&env, baseOptions(&env), "manifest 含未知字段: ['unexpected']");
    try writeFixture(&env, .{ .elf = elf, .drop_key = "optimize" });
    try expectRejected(&env, baseOptions(&env), "manifest 缺少字段: ['optimize']");
}

test "native payload rejects a wrong toolchain, optimize and linkage" {
    var env = try TestEnv.init("native-toolchain");
    defer env.deinit();
    const elf = try elfFixture(env.arena, 2, 62, PT_LOAD);
    try writeFixture(&env, .{ .elf = elf, .zig_version = "0.16.0" });
    try expectRejected(&env, baseOptions(&env), "manifest 工具链 '0.16.0' != '0.17.1'");
    try writeFixture(&env, .{ .elf = elf, .optimize = "Debug" });
    try expectRejected(&env, baseOptions(&env), "manifest optimize 必须是 ReleaseSafe");
    try writeFixture(&env, .{ .elf = elf, .linkage = "dynamic" });
    try expectRejected(&env, baseOptions(&env), "manifest linkage 必须是 static");
    try writeFixture(&env, .{ .elf = elf, .cpu = "bad cpu!" });
    try expectRejected(&env, baseOptions(&env), "manifest cpu 含非法字符");
}

test "native payload rejects a short build commit and mismatched expectations" {
    var env = try TestEnv.init("native-commit");
    defer env.deinit();
    const elf = try elfFixture(env.arena, 2, 62, PT_LOAD);
    try writeFixture(&env, .{ .elf = elf, .build_commit = "abc1234" });
    try expectRejected(&env, baseOptions(&env), "manifest buildCommit 必须为空或完整 40 位小写提交哈希");
    try writeFixture(&env, .{ .elf = elf, .build_commit = COMMIT_BB });
    var opts = baseOptions(&env);
    opts.expect_commit = "cccccccccccccccccccccccccccccccccccccccc";
    try expectRejected(&env, opts, "与期望");
    opts.expect_commit = COMMIT_BB;
    opts.expect_source_sha = "dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd";
    try expectRejected(&env, opts, "sourceSha256 与期望的源码闭包摘要不一致");
    opts.expect_source_sha = SHA_AA;
    var diag = env.diag();
    defer diag.deinit();
    _ = try nativePayload(env.arena, &diag, opts);
}

test "native payload rejects duplicate and non-allowlisted entries" {
    var env = try TestEnv.init("native-entries");
    defer env.deinit();
    const elf = try elfFixture(env.arena, 2, 62, PT_LOAD);
    const digest = util.sha256Hex(elf);
    const duplicate = try buildEntries(env.arena, elf, &digest, .{ .duplicate = true });
    try writeFixture(&env, .{ .elf = elf, .entry_override = duplicate });
    try expectRejected(&env, baseOptions(&env), "manifest 入口重复: rill-xray-agent-agent");

    const foreign = try buildEntries(env.arena, elf, &digest, .{ .evil = true });
    try writeFixture(&env, .{ .elf = elf, .entry_override = foreign });
    try expectRejected(&env, baseOptions(&env), "manifest 含非白名单入口: 'rill-xray-agent-evil'");

    try writeFixture(&env, .{ .elf = elf, .skip_entry = "rill-xray-agent-runtime" });
    try expectRejected(&env, baseOptions(&env), "manifest 缺少必要入口: ['rill-xray-agent-runtime']");
}

test "native payload rejects a digest or size mismatch" {
    var env = try TestEnv.init("native-digest");
    defer env.deinit();
    const elf = try elfFixture(env.arena, 2, 62, PT_LOAD);
    const wrong_digest = try std.fmt.allocPrint(
        env.arena,
        "[{{\"name\":\"rill-xray-agent-agent\",\"bytes\":{d},\"sha256\":\"" ++ SHA_AA ++ "\"}}]",
        .{elf.len},
    );
    try writeFixture(&env, .{ .elf = elf, .entry_override = wrong_digest });
    try expectRejected(&env, baseOptions(&env), "manifest 缺少必要入口");

    // Every entry present, but the agent digest is wrong.
    const digest = util.sha256Hex(elf);
    const mixed = try buildEntries(env.arena, elf, &digest, .{ .break_agent_digest = true });
    try writeFixture(&env, .{ .elf = elf, .entry_override = mixed });
    try expectRejected(&env, baseOptions(&env), "SHA-256 与 manifest 不一致");

    const short = try buildEntries(env.arena, elf, &digest, .{ .bump_agent_bytes = true });
    try writeFixture(&env, .{ .elf = elf, .entry_override = short });
    try expectRejected(&env, baseOptions(&env), "实际大小");
}

test "native payload rejects a wrong ELF class, machine, interp and dynamic linkage" {
    var env = try TestEnv.init("native-elf");
    defer env.deinit();
    const wrong_class = try elfFixture(env.arena, 1, 62, PT_LOAD);
    try writeFixture(&env, .{ .elf = wrong_class });
    try expectRejected(&env, baseOptions(&env), "ELF class 1 != 2");

    const wrong_machine = try elfFixture(env.arena, 2, 183, PT_LOAD);
    try writeFixture(&env, .{ .elf = wrong_machine });
    try expectRejected(&env, baseOptions(&env), "ELF machine 183 != 62");

    const interp = try elfFixture(env.arena, 2, 62, PT_INTERP);
    try writeFixture(&env, .{ .elf = interp });
    try expectRejected(&env, baseOptions(&env), "PT_INTERP");

    const dynamic = try elfFixture(env.arena, 2, 62, PT_DYNAMIC);
    try writeFixture(&env, .{ .elf = dynamic });
    try expectRejected(&env, baseOptions(&env), "PT_DYNAMIC");

    const no_load = try elfFixture(env.arena, 2, 62, 4); // PT_NOTE only
    try writeFixture(&env, .{ .elf = no_load });
    try expectRejected(&env, baseOptions(&env), "没有 PT_LOAD 段");

    const truncated = try elfFixture(env.arena, 2, 62, PT_LOAD);
    try writeFixture(&env, .{ .elf = truncated[0..40] });
    try expectRejected(&env, baseOptions(&env), "文件过小，不是有效 ELF");
}

test "arm payload requires the hard-float ABI and class 1" {
    var env = try TestEnv.init("native-arm");
    defer env.deinit();
    const soft = try elfFixture(env.arena, 1, 40, PT_LOAD);
    var opts = baseOptions(&env);
    opts.triple = "arm-linux-musleabihf";
    try writeFixture(&env, .{ .elf = soft, .triple = "arm-linux-musleabihf" });
    try expectRejected(&env, opts, "ARM 产物不是 hard-float ABI");

    const hard = try env.arena.dupe(u8, soft);
    std.mem.writeInt(u32, hard[36..][0..4], EF_ARM_ABI_FLOAT_HARD, .little);
    try writeFixture(&env, .{ .elf = hard, .triple = "arm-linux-musleabihf" });
    var diag = env.diag();
    defer diag.deinit();
    _ = try nativePayload(env.arena, &diag, opts);
}

test "native payload rejects a manifest target that differs from the triple" {
    var env = try TestEnv.init("native-target");
    defer env.deinit();
    const elf = try elfFixture(env.arena, 2, 62, PT_LOAD);
    try writeFixture(&env, .{ .elf = elf, .triple = "aarch64-linux-musl" });
    try expectRejected(&env, baseOptions(&env), "manifest target 'aarch64-linux-musl' != 'x86_64-linux-musl'");
}

test "native payload rejects a symlinked binary" {
    var env = try TestEnv.init("native-symlink");
    defer env.deinit();
    const elf = try elfFixture(env.arena, 2, 62, PT_LOAD);
    try writeFixture(&env, .{ .elf = elf });
    const target = try std.fmt.allocPrint(env.arena, "{s}/bin/rill-xray-agent-agent", .{env.root});
    const elsewhere = try std.fmt.allocPrint(env.arena, "{s}/elsewhere", .{env.root});
    try fsutil.writeAtomic(elsewhere, elf, 0o755);
    try fsutil.unlinkStrict(target);
    var tbuf: [4200:0]u8 = undefined;
    var ebuf: [4200:0]u8 = undefined;
    @memcpy(tbuf[0..target.len], target);
    tbuf[target.len] = 0;
    @memcpy(ebuf[0..elsewhere.len], elsewhere);
    ebuf[elsewhere.len] = 0;
    _ = std.os.linux.symlinkat(@as([*:0]const u8, @ptrCast(&ebuf)), std.os.linux.AT.FDCWD, @as([*:0]const u8, @ptrCast(&tbuf)));
    try expectRejected(&env, baseOptions(&env), "无法安全打开");
}

// ----------------------------------------------------------------- tar tests

fn tarHeader(name: []const u8, size: usize, typeflag: u8, linkname: []const u8) [512]u8 {
    var header: [512]u8 = @splat(0);
    @memcpy(header[0..name.len], name);
    @memcpy(header[100..108], "0000644\x00");
    @memcpy(header[108..116], "0000000\x00");
    @memcpy(header[116..124], "0000000\x00");
    var size_field: [13]u8 = undefined;
    const size_text = std.fmt.bufPrint(&size_field, "{o:0>11}\x00", .{size}) catch unreachable;
    @memcpy(header[124..136], size_text[0..12]);
    @memcpy(header[136..148], "00000000000\x00");
    @memcpy(header[148..156], "        ");
    header[156] = typeflag;
    if (linkname.len != 0) @memcpy(header[157..][0..linkname.len], linkname);
    @memcpy(header[257..263], "ustar\x00");
    @memcpy(header[263..265], "00");
    var sum: u64 = 0;
    for (header) |byte| sum += byte;
    var chk: [9]u8 = undefined;
    const chk_text = std.fmt.bufPrint(&chk, "{o:0>6}\x00 ", .{sum}) catch unreachable;
    @memcpy(header[148..156], chk_text[0..8]);
    return header;
}

fn appendTarMember(out: *std.array_list.Managed(u8), name: []const u8, data: []const u8, typeflag: u8) !void {
    try out.appendSlice(&tarHeader(name, data.len, typeflag, ""));
    try out.appendSlice(data);
    const pad = (512 - (data.len % 512)) % 512;
    try out.appendNTimes(0, pad);
}

fn gzipStored(alloc: Allocator, data: []const u8) ![]u8 {
    var out = std.array_list.Managed(u8).init(alloc);
    try out.appendSlice(&[_]u8{ 0x1f, 0x8b, 8, 0, 0, 0, 0, 0, 0, 0x03 });
    var offset: usize = 0;
    while (true) {
        const chunk = @min(data.len - offset, 65535);
        const last = offset + chunk >= data.len;
        try out.append(if (last) 0x01 else 0x00);
        try out.append(@intCast(chunk & 0xff));
        try out.append(@intCast((chunk >> 8) & 0xff));
        const nlen: u16 = ~@as(u16, @intCast(chunk));
        try out.append(@intCast(nlen & 0xff));
        try out.append(@intCast((nlen >> 8) & 0xff));
        try out.appendSlice(data[offset..][0..chunk]);
        offset += chunk;
        if (last) break;
    }
    const crc = std.hash.Crc32.hash(data);
    try out.append(@intCast(crc & 0xff));
    try out.append(@intCast((crc >> 8) & 0xff));
    try out.append(@intCast((crc >> 16) & 0xff));
    try out.append(@intCast((crc >> 24) & 0xff));
    const size: u32 = @intCast(data.len & 0xffffffff);
    try out.append(@intCast(size & 0xff));
    try out.append(@intCast((size >> 8) & 0xff));
    try out.append(@intCast((size >> 16) & 0xff));
    try out.append(@intCast((size >> 24) & 0xff));
    return out.toOwnedSlice();
}

const BundleFixture = struct {
    tar: std.array_list.Managed(u8),

    fn init(alloc: Allocator) BundleFixture {
        return .{ .tar = std.array_list.Managed(u8).init(alloc) };
    }

    fn member(self: *BundleFixture, name: []const u8, data: []const u8) !void {
        try appendTarMember(&self.tar, name, data, '0');
    }

    fn write(self: *BundleFixture, env: *TestEnv) ![]const u8 {
        try self.tar.appendNTimes(0, 1024);
        const gz = try gzipStored(env.arena, self.tar.items);
        const path = try std.fmt.allocPrint(env.arena, "{s}/bundle.tar.gz", .{env.root});
        try fsutil.writeAtomic(path, gz, 0o644);
        return path;
    }
};

test "bundle accepts the canonical layout" {
    var env = try TestEnv.init("bundle-ok");
    defer env.deinit();
    var fixture = BundleFixture.init(env.arena);
    try fixture.member("rill_payload/PROVENANCE/VERSION", "1\n");
    try fixture.member("scripts/rill_xray_agent_install.sh", "#!/bin/sh\n");
    try fixture.member("systemd/rill-xray-agent-runtime.service", "[Unit]\n");
    try fixture.member("assets/zig/x86_64-linux-musl/manifest.json", "{}\n");
    try fixture.member("assets/zig/x86_64-linux-musl/SHA256SUMS", "\n");
    for (PRODUCTION_ENTRYPOINTS) |entry| {
        const name = try std.fmt.allocPrint(env.arena, "assets/zig/x86_64-linux-musl/bin/{s}", .{entry});
        try fixture.member(name, "ELF");
    }
    const path = try fixture.write(&env);
    var diag = env.diag();
    defer diag.deinit();
    const members = try bundle(env.arena, &diag, path);
    try testing.expectEqual(@as(usize, 5 + PRODUCTION_ENTRYPOINTS.len), members);
}

test "bundle rejects path escapes, symlinks, duplicates and unknown tops" {
    var env = try TestEnv.init("bundle-bad");
    defer env.deinit();

    var escape = BundleFixture.init(env.arena);
    try escape.member("../evil", "x");
    try escape.member("assets/zig/x86_64-linux-musl/manifest.json", "{}");
    var path = try escape.write(&env);
    var diag = env.diag();
    defer diag.deinit();
    try testing.expectError(Failure.Rejected, bundle(env.arena, &diag, path));
    try testing.expect(std.mem.indexOf(u8, diag.text(), "'..'") != null);

    var absolute = BundleFixture.init(env.arena);
    try absolute.member("assets/zig/x86_64-linux-musl/manifest.json", "{}");
    try appendTarMember(&absolute.tar, "/etc/passwd", "x", '0');
    path = try absolute.write(&env);
    try testing.expectError(Failure.Rejected, bundle(env.arena, &diag, path));
    try testing.expect(std.mem.indexOf(u8, diag.text(), "绝对路径") != null);

    var link = BundleFixture.init(env.arena);
    try link.member("assets/zig/x86_64-linux-musl/manifest.json", "{}");
    try appendTarMember(&link.tar, "scripts/evil", "", '2');
    path = try link.write(&env);
    try testing.expectError(Failure.Rejected, bundle(env.arena, &diag, path));
    try testing.expect(std.mem.indexOf(u8, diag.text(), "符号链接成员: scripts/evil") != null);

    var duplicate = BundleFixture.init(env.arena);
    try duplicate.member("assets/zig/x86_64-linux-musl/manifest.json", "{}");
    try duplicate.member("scripts/a.sh", "a");
    try duplicate.member("scripts/a.sh", "b");
    path = try duplicate.write(&env);
    try testing.expectError(Failure.Rejected, bundle(env.arena, &diag, path));
    try testing.expect(std.mem.indexOf(u8, diag.text(), "成员重复: scripts/a.sh") != null);

    var unknown = BundleFixture.init(env.arena);
    try unknown.member("assets/zig/x86_64-linux-musl/manifest.json", "{}");
    try unknown.member("docs/README.md", "x");
    path = try unknown.write(&env);
    try testing.expectError(Failure.Rejected, bundle(env.arena, &diag, path));
    try testing.expect(std.mem.indexOf(u8, diag.text(), "未知顶层成员: docs/README.md") != null);

    var excluded = BundleFixture.init(env.arena);
    try excluded.member("assets/zig/x86_64-linux-musl/manifest.json", "{}");
    try excluded.member("scripts/rill_xray_agent_bootstrap.sh", "x");
    path = try excluded.write(&env);
    try testing.expectError(Failure.Rejected, bundle(env.arena, &diag, path));
    try testing.expect(std.mem.indexOf(u8, diag.text(), "被排除的成员") != null);

    var missing = BundleFixture.init(env.arena);
    try missing.member("scripts/rill_xray_agent_install.sh", "x");
    path = try missing.write(&env);
    try testing.expectError(Failure.Rejected, bundle(env.arena, &diag, path));
    try testing.expect(std.mem.indexOf(u8, diag.text(), "缺少原生载荷 manifest") != null);

    var foreign = BundleFixture.init(env.arena);
    try foreign.member("assets/zig/x86_64-linux-musl/manifest.json", "{}");
    try foreign.member("assets/zig/x86_64-linux-musl/bin/rill-xray-agent-evil", "x");
    path = try foreign.write(&env);
    try testing.expectError(Failure.Rejected, bundle(env.arena, &diag, path));
    try testing.expect(std.mem.indexOf(u8, diag.text(), "白名单外的原生载荷成员") != null);
}

test "config rejects privileged defaults" {
    var env = try TestEnv.init("config");
    defer env.deinit();
    const path = try std.fmt.allocPrint(env.arena, "{s}/config.json", .{env.root});
    var diag = env.diag();
    defer diag.deinit();
    try fsutil.writeAtomic(
        path,
        "{\"routeAssistEnabled\": false, \"boundedAutoAllowed\": false, \"mode\": \"observe-only\"}",
        0o644,
    );
    try config(env.arena, &diag, path);
    try fsutil.writeAtomic(
        path,
        "{\"routeAssistEnabled\": true, \"boundedAutoAllowed\": false, \"mode\": \"normal\"}",
        0o644,
    );
    try testing.expectError(Failure.Rejected, config(env.arena, &diag, path));
    try fsutil.writeAtomic(
        path,
        "{\"routeAssistEnabled\": false, \"boundedAutoAllowed\": true, \"mode\": \"normal\"}",
        0o644,
    );
    try testing.expectError(Failure.Rejected, config(env.arena, &diag, path));
    try fsutil.writeAtomic(
        path,
        "{\"routeAssistEnabled\": false, \"boundedAutoAllowed\": false, \"mode\": \"auto\"}",
        0o644,
    );
    try testing.expectError(Failure.Rejected, config(env.arena, &diag, path));
}

test "release requires supported but unreleased capabilities" {
    var env = try TestEnv.init("release");
    defer env.deinit();
    const path = try std.fmt.allocPrint(env.arena, "{s}/release-capabilities.json", .{env.root});
    var diag = env.diag();
    defer diag.deinit();
    try fsutil.writeAtomic(
        path,
        "{\"schemaVersion\":1,\"features\":{\"routeAssist\":{\"supported\":true,\"released\":false}," ++
            "\"boundedAuto\":{\"supported\":true,\"released\":false}}}",
        0o644,
    );
    try release(env.arena, &diag, path);
    try fsutil.writeAtomic(
        path,
        "{\"schemaVersion\":1,\"features\":{\"routeAssist\":{\"supported\":true,\"released\":true}," ++
            "\"boundedAuto\":{\"supported\":true,\"released\":false}}}",
        0o644,
    );
    try testing.expectError(Failure.Rejected, release(env.arena, &diag, path));
    try fsutil.writeAtomic(
        path,
        "{\"schemaVersion\":1,\"features\":{\"routeAssist\":{\"supported\":false,\"released\":false}," ++
            "\"boundedAuto\":{\"supported\":true,\"released\":false}}}",
        0o644,
    );
    try testing.expectError(Failure.Rejected, release(env.arena, &diag, path));
    try fsutil.writeAtomic(path, "{\"schemaVersion\":2,\"features\":{}}", 0o644);
    try testing.expectError(Failure.Rejected, release(env.arena, &diag, path));
}

test "implementation records both implementations" {
    var env = try TestEnv.init("implementation");
    defer env.deinit();
    const out = try std.fmt.allocPrint(env.arena, "{s}/implementation.json", .{env.root});
    var diag = env.diag();
    defer diag.deinit();
    try writeImplementation(env.arena, &diag, .{
        .out = out,
        .triple = "aarch64-linux-musl",
        .implementation = "zig",
        .build_commit = COMMIT_BB,
        .source_sha256 = SHA_AA,
        .explicit = true,
    });
    const bytes = try fsutil.readFileAlloc(env.arena, out, 1 << 20);
    try testing.expect(std.mem.indexOf(u8, bytes, "\"implementation\": \"zig\"") != null);
    try testing.expect(std.mem.indexOf(u8, bytes, "\"target\": \"aarch64-linux-musl\"") != null);
    try testing.expect(std.mem.indexOf(u8, bytes, "\"buildCommit\": \"" ++ COMMIT_BB ++ "\"") != null);
    try testing.expect(std.mem.indexOf(u8, bytes, "\"sourceSha256\": \"" ++ SHA_AA ++ "\"") != null);
    try testing.expect(std.mem.indexOf(u8, bytes, "\"explicit\": true") != null);
    try testing.expect(std.mem.indexOf(u8, bytes, "\"reason\"") == null);
    const stat = try fsutil.statNoFollow(out);
    try testing.expectEqual(@as(u32, 0o644), stat.mode & 0o777);

    try writeImplementation(env.arena, &diag, .{
        .out = out,
        .triple = "x86_64-linux-musl",
        .implementation = "python",
        .explicit = true,
        .reason = "operator selected the complete Python implementation",
    });
    const python_bytes = try fsutil.readFileAlloc(env.arena, out, 1 << 20);
    try testing.expect(std.mem.indexOf(u8, python_bytes, "\"implementation\": \"python\"") != null);
    try testing.expect(std.mem.indexOf(u8, python_bytes, "\"reason\":") != null);
    try testing.expect(std.mem.indexOf(u8, python_bytes, "\"target\"") == null);

    try testing.expectError(Failure.Rejected, implementationValue(env.arena, &diag, .{
        .out = out,
        .triple = "x86_64-linux-musl",
        .implementation = "rust",
    }));
    try testing.expectError(Failure.Rejected, implementationValue(env.arena, &diag, .{
        .out = out,
        .triple = "x86_64-linux-musl",
        .build_commit = "abc1234",
    }));
}
