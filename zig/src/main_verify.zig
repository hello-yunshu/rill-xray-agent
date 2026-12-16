//! rill-xray-agent-verify: the static verification helper the install, upgrade
//! and uninstall chains call on hosts that have no Python.
//!
//!   rill-xray-agent-verify native-payload --root DIR --triple TRIPLE
//!       (--check | --dest DIR --record FILE)
//!       [--expect-commit SHA40] [--expect-source-sha HEX64]
//!   rill-xray-agent-verify bundle FILE
//!   rill-xray-agent-verify config FILE
//!   rill-xray-agent-verify release FILE
//!   rill-xray-agent-verify implementation --out FILE --triple T
//!       [--implementation zig|python] [--build-commit SHA40]
//!       [--source-sha HEX64] [--explicit] [--reason TEXT]
//!
//! Exit codes: 0 = verified, 2 = rejected (the reason is on stderr),
//! 64 = usage error (EX_USAGE).
const std = @import("std");
const util = @import("util.zig");
const verify = @import("verify.zig");

const EXIT_REJECTED: u8 = 2;
const EXIT_USAGE: u8 = 64;

fn writeStdout(bytes: []const u8) void {
    _ = std.os.linux.write(1, bytes.ptr, bytes.len);
}

fn writeStderr(bytes: []const u8) void {
    _ = std.os.linux.write(2, bytes.ptr, bytes.len);
}

fn usageFail(comptime fmt: []const u8, args: anytype) noreturn {
    writeStderr("usage: rill-xray-agent-verify <native-payload|bundle|config|release|implementation> ...\n");
    var buf: [1024]u8 = undefined;
    const msg = std.fmt.bufPrint(&buf, fmt, args) catch fmt;
    writeStderr("rill-xray-agent-verify: 用法错误: ");
    writeStderr(msg);
    writeStderr("\n");
    std.process.exit(EXIT_USAGE);
}

fn rejectExit(diag: *const verify.Diag, err: verify.Failure) noreturn {
    writeStderr("原生载荷校验失败: ");
    if (err == error.OutOfMemory) {
        writeStderr("内存不足");
    } else if (diag.text().len == 0) {
        writeStderr("未指明原因");
    } else {
        writeStderr(diag.text());
    }
    writeStderr("\n");
    std.process.exit(EXIT_REJECTED);
}

fn printLine(alloc: std.mem.Allocator, comptime fmt: []const u8, args: anytype) void {
    const text = std.fmt.allocPrint(alloc, fmt, args) catch return;
    writeStdout(text);
    writeStdout("\n");
}

fn needValue(args: []const []const u8, index: *usize, flag: []const u8) []const u8 {
    index.* += 1;
    if (index.* >= args.len) usageFail("{s} 需要取值", .{flag});
    return args[index.*];
}

fn nativePayload(alloc: std.mem.Allocator, args: []const []const u8) void {
    var root: ?[]const u8 = null;
    var triple: ?[]const u8 = null;
    var dest: ?[]const u8 = null;
    var record: ?[]const u8 = null;
    var expect_commit: []const u8 = "";
    var expect_source: []const u8 = "";
    var check = false;
    var index: usize = 2;
    while (index < args.len) : (index += 1) {
        const arg = args[index];
        if (util.eql(arg, "--root")) {
            root = needValue(args, &index, arg);
        } else if (util.eql(arg, "--triple")) {
            triple = needValue(args, &index, arg);
        } else if (util.eql(arg, "--dest")) {
            dest = needValue(args, &index, arg);
        } else if (util.eql(arg, "--record")) {
            record = needValue(args, &index, arg);
        } else if (util.eql(arg, "--expect-commit")) {
            expect_commit = needValue(args, &index, arg);
        } else if (util.eql(arg, "--expect-source-sha")) {
            expect_source = needValue(args, &index, arg);
        } else if (util.eql(arg, "--check")) {
            check = true;
        } else {
            usageFail("未知参数: {s}", .{arg});
        }
    }
    const root_value = root orelse usageFail("native-payload 需要 --root", .{});
    const triple_value = triple orelse usageFail("native-payload 需要 --triple", .{});
    if (dest != null and check) usageFail("--check 与 --dest 互斥", .{});
    if (dest == null and record == null and !check) usageFail("native-payload 需要 --check 或 --dest/--record", .{});
    if (dest != null and record == null) usageFail("--dest 需要同时给出 --record", .{});

    var diag = verify.Diag.init(alloc);
    const options = verify.NativeOptions{
        .root = root_value,
        .triple = triple_value,
        .dest = dest,
        .record_path = record,
        .expect_commit = expect_commit,
        .expect_source_sha = expect_source,
    };
    const staged = verify.nativePayload(alloc, &diag, options) catch |err| rejectExit(&diag, err);
    printLine(alloc, "native payload ok: {s} ({d} 个入口)", .{ triple_value, staged.files.len });
}

fn bundleCheck(alloc: std.mem.Allocator, args: []const []const u8) void {
    if (args.len != 3) usageFail("bundle 需要且只需要一个文件参数", .{});
    var diag = verify.Diag.init(alloc);
    const members = verify.bundle(alloc, &diag, args[2]) catch |err| rejectExit(&diag, err);
    printLine(alloc, "bundle ok: {s} ({d} 个成员)", .{ args[2], members });
}

fn documentCheck(alloc: std.mem.Allocator, args: []const []const u8, comptime what: []const u8) void {
    if (args.len != 3) usageFail("{s} 需要且只需要一个文件参数", .{what});
    var diag = verify.Diag.init(alloc);
    if (comptime util.eql(what, "config")) {
        verify.config(alloc, &diag, args[2]) catch |err| rejectExit(&diag, err);
    } else {
        verify.release(alloc, &diag, args[2]) catch |err| rejectExit(&diag, err);
    }
    printLine(alloc, "{s} ok: {s}", .{ what, args[2] });
}

fn implementationCmd(alloc: std.mem.Allocator, args: []const []const u8) void {
    var out: ?[]const u8 = null;
    var triple: ?[]const u8 = null;
    var implementation: []const u8 = "zig";
    var build_commit: []const u8 = "";
    var source_sha: []const u8 = "";
    var explicit = false;
    var reason: ?[]const u8 = null;
    var index: usize = 2;
    while (index < args.len) : (index += 1) {
        const arg = args[index];
        if (util.eql(arg, "--out")) {
            out = needValue(args, &index, arg);
        } else if (util.eql(arg, "--triple")) {
            triple = needValue(args, &index, arg);
        } else if (util.eql(arg, "--implementation")) {
            implementation = needValue(args, &index, arg);
        } else if (util.eql(arg, "--build-commit")) {
            build_commit = needValue(args, &index, arg);
        } else if (util.eql(arg, "--source-sha")) {
            source_sha = needValue(args, &index, arg);
        } else if (util.eql(arg, "--explicit")) {
            explicit = true;
        } else if (util.eql(arg, "--reason")) {
            reason = needValue(args, &index, arg);
        } else {
            usageFail("未知参数: {s}", .{arg});
        }
    }
    const out_value = out orelse usageFail("implementation 需要 --out", .{});
    const triple_value = triple orelse usageFail("implementation 需要 --triple", .{});
    if (!verify.isSupportedTriple(triple_value)) {
        usageFail("不支持的架构契约: {s}", .{triple_value});
    }
    if (!util.eql(implementation, "zig") and !util.eql(implementation, "python")) {
        usageFail("--implementation 只能是 zig 或 python", .{});
    }
    if (build_commit.len != 0 and !verify.isHexCommit(build_commit)) {
        usageFail("--build-commit 必须是完整 40 位小写提交哈希", .{});
    }
    if (source_sha.len != 0 and !verify.isHexSha256(source_sha)) {
        usageFail("--source-sha 必须是 64 位小写十六进制", .{});
    }
    var diag = verify.Diag.init(alloc);
    verify.writeImplementation(alloc, &diag, .{
        .out = out_value,
        .triple = triple_value,
        .implementation = implementation,
        .build_commit = build_commit,
        .source_sha256 = source_sha,
        .explicit = explicit,
        .reason = reason,
    }) catch |err| rejectExit(&diag, err);
    printLine(alloc, "implementation ok: {s} ({s})", .{ out_value, implementation });
}

pub fn main(init: std.process.Init) !void {
    // Oneshot entrypoint: process-lifetime arena-style allocation, no
    // DebugAllocator leak report on exit (stderr must stay clean).
    const alloc = std.heap.smp_allocator;
    util.setEnviron(init.minimal.environ);
    const arena = init.arena.allocator();
    _ = util.setScratch(arena);
    const args = try init.minimal.args.toSlice(arena);
    if (args.len < 2) usageFail("缺少子命令", .{});
    const command = args[1];
    if (util.eql(command, "native-payload")) {
        nativePayload(arena, args);
    } else if (util.eql(command, "bundle")) {
        bundleCheck(arena, args);
    } else if (util.eql(command, "config")) {
        documentCheck(arena, args, "config");
    } else if (util.eql(command, "release")) {
        documentCheck(arena, args, "release");
    } else if (util.eql(command, "implementation")) {
        implementationCmd(arena, args);
    } else if (util.eql(command, "-h") or util.eql(command, "--help")) {
        writeStdout(
            \\usage: rill-xray-agent-verify native-payload --root DIR --triple TRIPLE
            \\         (--check | --dest DIR --record FILE)
            \\         [--expect-commit SHA40] [--expect-source-sha HEX64]
            \\       rill-xray-agent-verify bundle FILE
            \\       rill-xray-agent-verify config FILE
            \\       rill-xray-agent-verify release FILE
            \\       rill-xray-agent-verify implementation --out FILE --triple T
            \\         [--implementation zig|python] [--build-commit SHA40]
            \\         [--source-sha HEX64] [--explicit] [--reason TEXT]
            \\
        );
    } else {
        usageFail("未知子命令: {s}", .{command});
    }
    _ = alloc;
}
