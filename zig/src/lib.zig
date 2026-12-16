pub const util = @import("util.zig");
pub const fsutil = @import("fsutil.zig");
pub const auth = @import("auth.zig");
pub const audit = @import("audit.zig");
pub const state = @import("state.zig");
pub const operation = @import("operation.zig");
pub const journal = @import("journal.zig");
pub const health = @import("health.zig");
pub const ipc = @import("ipc.zig");
pub const policy = @import("policy.zig");
pub const payload = @import("payload.zig");
pub const route = @import("route.zig");
pub const doctor = @import("doctor.zig");
pub const rillml = @import("rillml.zig");
pub const runtime_service = @import("runtime_service.zig");
pub const apply = @import("apply.zig");
pub const observer = @import("observer.zig");
pub const root_txn = @import("root_txn.zig");
pub const route_compiler = @import("route_compiler.zig");
pub const process_util = @import("process_util.zig");
pub const archive_verify = @import("archive_verify.zig");
pub const payload_verify = @import("payload_verify.zig");
// backup.zig is imported directly by the manage entrypoint and by the test
// root; it is deliberately NOT part of the Runtime's lib closure.

test {
    _ = util;
    _ = fsutil;
    _ = auth;
    _ = audit;
    _ = state;
    _ = operation;
    _ = journal;
    _ = health;
    _ = ipc;
    _ = policy;
    _ = payload;
    _ = route;
    _ = doctor;
    _ = rillml;
    _ = runtime_service;
    _ = apply;
    _ = observer;
    _ = root_txn;
    _ = route_compiler;
    _ = process_util;
    _ = archive_verify;
    _ = payload_verify;
}
