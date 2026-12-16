//! Isolated RillML consumer black-box entrypoint. The production CLI can call
//! `rillml.dispatchCli` directly; this binary is also useful for differential
//! tests and does not alter the existing CLI command tree.
const std = @import("std");
const util = @import("util.zig");
const rillml = @import("rillml.zig");

fn emit(alloc: std.mem.Allocator, value: util.Value) !void {
    const body = try util.prettyAlloc(alloc, value);
    _ = std.os.linux.write(1, body.ptr, body.len);
    _ = std.os.linux.write(1, "\n", 1);
}

fn failure(alloc: std.mem.Allocator, err: anyerror) !void {
    var envelope = util.objAlloc(alloc);
    try util.putInt(&envelope, "schemaVersion", 3);
    try util.putStr(&envelope, "requestId", "local");
    try util.putBool(&envelope, "ok", false);
    var e = util.objAlloc(alloc);
    try util.putStr(&e, "code", rillml.errorCode(err));
    try util.putStr(&e, "reason", rillml.errorReason(err));
    try util.putStr(&e, "message", rillml.errorMessage(err));
    try util.put(&envelope, "error", e);
    try emit(alloc, envelope);
}

pub fn main(init: std.process.Init) !void {
    const alloc = init.arena.allocator();
    util.setEnviron(init.minimal.environ);
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len < 4) {
        try failure(alloc, error.BadUsage);
        std.process.exit(1);
    }
    // argv[1] = --rillml-root, argv[2] = root, argv[3] = command.
    if (!std.mem.eql(u8, args[1], "--rillml-root")) {
        try failure(alloc, error.BadUsage);
        std.process.exit(1);
    }
    const result = rillml.dispatchCli(alloc, args[2], args[3..]) catch |err| {
        try failure(alloc, err);
        std.process.exit(1);
    };
    var envelope = util.objAlloc(alloc);
    try util.putInt(&envelope, "schemaVersion", 3);
    try util.putStr(&envelope, "requestId", "local");
    try util.putBool(&envelope, "ok", true);
    try util.put(&envelope, "result", result);
    try emit(alloc, envelope);
}
