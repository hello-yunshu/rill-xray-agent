//! rill-xray-agent-inspect (native Zig): interpreter-free JSON/socket probes
//! used by the management shell.
const std = @import("std");
const util = @import("util.zig");
const inspect = @import("inspect.zig");

pub fn main(init: std.process.Init) !void {
    util.setEnviron(init.minimal.environ);
    const alloc = std.heap.smp_allocator;
    _ = util.setScratch(alloc);
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    std.process.exit(inspect.dispatch(alloc, args));
}
