//! Native install/bootstrap/verify helper.
const std = @import("std");
const lib = @import("lib.zig");
const util = lib.util;
const fs = lib.fsutil;
const payload_verify = @import("payload_verify.zig");
const archive = @import("archive_verify.zig");
const process_util = @import("process_util.zig");

fn usage() void {
    std.debug.print(
        \\usage: rill-xray-agent-install <command> [options]
        \\commands:
        \\  payload --root DIR --triple T (--check | --dest DIR --record FILE)
        \\          [--expect-commit SHA] [--expect-source-sha SHA]
        \\  unit-args FILE
        \\  saved-mode CONFIG_JSON
        \\  bundle --file BUNDLE --sha256 SHA --extract DIR [--expect-commit SHA]
        \\
    , .{});
}

const Args = struct {
    map: std.StringHashMap([]const u8),
    fn init(alloc: std.mem.Allocator, argv: []const []const u8) !Args {
        var map = std.StringHashMap([]const u8).init(alloc);
        var i: usize = 0;
        while (i < argv.len) : (i += 1) {
            const key = argv[i];
            if (!std.mem.startsWith(u8, key, "--")) continue;
            if (i + 1 >= argv.len) return error.BadUsage;
            try map.put(key[2..], argv[i + 1]);
            i += 1;
        }
        return .{ .map = map };
    }
    fn get(self: Args, key: []const u8) ?[]const u8 {
        return self.map.get(key);
    }
    fn need(self: Args, key: []const u8) ![]const u8 {
        return self.get(key) orelse error.BadUsage;
    }
};

fn emit(v: util.Value) !void {
    const body = try util.pyJsonDumps(util.scratch(), v);
    defer util.scratch().free(body);
    _ = std.os.linux.write(1, body.ptr, body.len);
    _ = std.os.linux.write(1, "\n", 1);
}

fn payload(alloc: std.mem.Allocator, args: Args) !void {
    const root = try args.need("root");
    const triple = try args.need("triple");
    const commit = args.get("expect-commit") orelse "";
    const source = args.get("expect-source-sha") orelse "";
    const verified = try payload_verify.verifyDirectory(alloc, root, triple, commit, source);
    if (args.get("dest")) |dest| {
        const record_path = try args.need("record");
        try fs.mkdirp(dest);
        for (verified.files.array.items) |entry| {
            const name = util.getStr(entry, "name").?;
            const src = try std.fmt.allocPrint(alloc, "{s}/bin/{s}", .{ root, name });
            defer alloc.free(src);
            const data = try fs.readFileAlloc(alloc, src, payload_verify.MAX_BINARY_BYTES);
            defer alloc.free(data);
            const dst = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ dest, name });
            defer alloc.free(dst);
            try fs.writeAtomic(dst, data, 0o755);
        }
        try fs.writeJson(alloc, record_path, verified.value, 0o644);
    }
    try emit(verified.value);
}

/// Return the arguments following argv[0] from the last non-empty ExecStart.
/// This implements the POSIX shell quoting used by the shipped unit files,
/// without evaluating expansions or executing anything.
fn unitArgs(alloc: std.mem.Allocator, path: []const u8) !void {
    const bytes = try fs.readFileAlloc(alloc, path, 1024 * 1024);
    defer alloc.free(bytes);
    var last: ?[]const u8 = null;
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (std.mem.startsWith(u8, trimmed, "ExecStart=") and trimmed.len > 10) {
            const value = std.mem.trim(u8, trimmed[10..], " \t");
            if (value.len > 0 and !std.mem.eql(u8, value, "ExecStart=")) last = value;
        }
    }
    const line = last orelse return error.BadUnit;
    var argv = std.array_list.Managed([]const u8).init(alloc);
    var current = std.array_list.Managed(u8).init(alloc);
    var quote: u8 = 0;
    var escaped = false;
    var started = false;
    for (line) |c| {
        if (escaped) {
            try current.append(c);
            escaped = false;
            started = true;
            continue;
        }
        if (c == '\\' and quote != '\'') {
            escaped = true;
            started = true;
            continue;
        }
        if (quote != 0) {
            if (c == quote) quote = 0 else try current.append(c);
            started = true;
            continue;
        }
        if (c == '\'' or c == '"') {
            quote = c;
            started = true;
        } else if (c == ' ' or c == '\t') {
            if (started or current.items.len > 0) {
                try argv.append(try current.toOwnedSlice());
                current = std.array_list.Managed(u8).init(alloc);
            }
            started = false;
        } else {
            try current.append(c);
            started = true;
        }
    }
    if (escaped or quote != 0) return error.BadUnit;
    if (started or current.items.len > 0) try argv.append(try current.toOwnedSlice());
    if (argv.items.len == 0) return error.BadUnit;
    var out = std.array_list.Managed(u8).init(alloc);
    for (argv.items[1..], 0..) |arg, idx| {
        if (idx != 0) try out.append(' ');
        try out.appendSlice(arg);
    }
    _ = std.os.linux.write(1, out.items.ptr, out.items.len);
    _ = std.os.linux.write(1, "\n", 1);
}

fn savedMode(alloc: std.mem.Allocator, path: []const u8) !void {
    const parsed = try fs.readJson(alloc, path);
    defer parsed.deinit();
    const mode = util.getStr(parsed.value, "mode") orelse return error.InvalidMode;
    if (!lib.policy.inList(&lib.policy.MODES, mode)) return error.InvalidMode;
    _ = std.os.linux.write(1, mode.ptr, mode.len);
    _ = std.os.linux.write(1, "\n", 1);
}

fn shaMatches(bytes: []const u8, expected: []const u8) bool {
    const got = util.sha256Hex(bytes);
    return std.mem.eql(u8, &got, expected);
}

fn bundle(alloc: std.mem.Allocator, io: std.Io, args: Args) !void {
    const file = try args.need("file");
    const expected_sha = try args.need("sha256");
    const dest = try args.need("extract");
    if (expected_sha.len != 64) return error.BadUsage;
    const compressed = try fs.readFileAlloc(alloc, file, archive.MAX_BUNDLE_BYTES);
    defer alloc.free(compressed);
    if (!shaMatches(compressed, expected_sha)) return error.BundleDigestMismatch;
    const tar_bytes = try archive.verifyGzip(alloc, compressed);

    try fs.mkdirp(dest);
    const parent = fs.dirname(dest);
    const verified_tar = try std.fmt.allocPrint(alloc, "{s}/.verified-bundle.tar", .{parent});
    defer alloc.free(verified_tar);
    try fs.writeAtomic(verified_tar, tar_bytes, 0o600);
    defer fs.unlink(verified_tar);
    const result = try process_util.run(alloc, io, &.{
        "/bin/tar", "--no-same-owner", "--no-same-permissions", "-xf", verified_tar, "-C", dest,
    }, 120 * std.time.ns_per_s);
    if (result.exit_code != 0) return error.ExtractFailed;

    // Archive safety and the outer digest are proven here. The installer then
    // verifies the selected architecture's manifest/ELF identity before any
    // staged binary is executed. Keeping those separate allows the same
    // bootstrap helper to recover an older immutable bundle during rollback.
    var out = util.objAlloc(alloc);
    try util.putBool(&out, "ok", true);
    try util.putStr(&out, "sha256", expected_sha);
    try util.putStr(&out, "extracted", dest);
    try emit(out);
}

fn stageCheck(alloc: std.mem.Allocator, io: std.Io, root: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    var files = std.array_list.Managed([]u8).init(a);
    try collectRegular(a, root, &files);
    const opt = try std.fmt.allocPrint(a, "{s}/opt/rill-xray-agent", .{root});
    const old_scratch = util.setScratch(a);
    defer _ = util.setScratch(old_scratch);
    for (files.items) |path| {
        if (std.mem.startsWith(u8, path, opt) and std.mem.endsWith(u8, path, ".py"))
            return error.PythonPayloadLeak;
        if (std.mem.endsWith(u8, path, ".sh")) {
            const r = try process_util.run(a, io, &.{ "/bin/bash", "-n", path }, 30 * std.time.ns_per_s);
            if (r.exit_code != 0) return error.InvalidShell;
        }
    }
}

fn collectRegular(alloc: std.mem.Allocator, dir: []const u8, out: *std.array_list.Managed([]u8)) !void {
    const names = try fs.listNamesStrict(alloc, dir);
    for (names) |name| {
        const path = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ dir, name });
        const st = try fs.statNoFollow(path);
        if (std.os.linux.S.ISLNK(st.mode)) return error.UnsafePayloadFileType;
        if (std.os.linux.S.ISDIR(st.mode)) {
            try collectRegular(alloc, path, out);
        } else if (!std.os.linux.S.ISREG(st.mode)) {
            return error.UnsafePayloadFileType;
        } else {
            try out.append(path);
        }
    }
}

pub fn main(init: std.process.Init) !void {
    // Oneshot verifier: all parsed manifests and the decompressed archive live
    // until process exit. Init's arena reclaims the whole bounded allocation
    // set once, avoiding per-container leak reports from the safe allocator.
    const alloc = init.arena.allocator();
    util.setEnviron(init.minimal.environ);
    const argv = try init.minimal.args.toSlice(init.arena.allocator());
    if (argv.len < 2) {
        usage();
        std.process.exit(64);
    }
    const command = argv[1];
    const args = Args.init(alloc, argv[2..]) catch {
        usage();
        std.process.exit(64);
    };
    if (std.mem.eql(u8, command, "payload")) {
        payload(alloc, args) catch |err| {
            std.debug.print("native payload verification failed: {s}\n", .{@errorName(err)});
            std.process.exit(66);
        };
    } else if (std.mem.eql(u8, command, "unit-args")) {
        unitArgs(alloc, try args.need("file")) catch std.process.exit(67);
    } else if (std.mem.eql(u8, command, "stage-check")) {
        stageCheck(alloc, init.io, try args.need("root")) catch |err| {
            std.debug.print("stage check failed: {s}\n", .{@errorName(err)});
            std.process.exit(65);
        };
    } else if (std.mem.eql(u8, command, "saved-mode")) {
        savedMode(alloc, try args.need("config")) catch std.process.exit(65);
    } else if (std.mem.eql(u8, command, "bundle")) {
        bundle(alloc, init.io, args) catch |err| {
            std.debug.print("bundle verification failed: {s}\n", .{@errorName(err)});
            std.process.exit(65);
        };
    } else {
        usage();
        std.process.exit(64);
    }
}
