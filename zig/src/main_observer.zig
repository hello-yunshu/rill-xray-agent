//! rill-xray-agent-observer (native Zig): root host observer entrypoint.
//!
//! Native replacement for `scripts/rill_xray_agent_observe.py`. One run:
//!
//!   1. capture the safe observation document (config summaries, bounded
//!      validation probes, service state),
//!   2. take the cross-process observer mutex,
//!   3. recover the event journal, complete any pending transition from its
//!      durable checkpoint, then commit the new observation exactly once,
//!   4. atomically publish the safe route-topology projection (0640),
//!   5. print the observation document as canonical JSON on stdout.
//!
//! The observer never mutates the host: it only reads installed Xray/Nginx
//! state and writes safe metadata (digests, sizes, booleans, return codes).
//! Any failure exits non-zero without leaving a half-written document behind.
const std = @import("std");
const util = @import("util.zig");
const observer = @import("observer.zig");

fn writeStdout(bytes: []const u8) void {
    var off: usize = 0;
    while (off < bytes.len) {
        const rc = std.os.linux.write(1, bytes.ptr + off, bytes.len - off);
        switch (std.os.linux.errno(rc)) {
            .SUCCESS => {
                if (rc == 0) return;
                off += rc;
            },
            .INTR => continue,
            else => return,
        }
    }
}

fn fail(comptime stage: []const u8, detail: []const u8) noreturn {
    // stderr only: stdout stays byte-clean so a caller never sees a partial
    // document, and the observation/topology files were never written.
    std.debug.print("rill-xray-agent-observer: {s}: {s}\n", .{ stage, detail });
    std.process.exit(1);
}

pub fn main(init: std.process.Init) !void {
    util.setEnviron(init.minimal.environ);
    var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    _ = util.setScratch(alloc);

    const paths = observer.Paths.fromEnv(alloc) catch |err| fail("paths", @errorName(err));
    const data = observer.observeTransaction(alloc, paths) catch |err| fail("observe", @errorName(err));
    const body = util.canonicalAlloc(alloc, data) catch |err| fail("encode", @errorName(err));
    writeStdout(body);
    writeStdout("\n");
    std.process.exit(0);
}
