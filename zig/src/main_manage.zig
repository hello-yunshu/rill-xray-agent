//! Production entrypoint for manager/verify business rules.
const std = @import("std");
const manage = @import("manage.zig");

pub fn main(init: std.process.Init) !void {
    const alloc = init.arena.allocator();
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len < 2) {
        var ctx = manage.Context{
            .alloc = alloc,
            .io = init.io,
            .env = init.environ_map,
            .arena = init.arena.allocator(),
        };
        manage.usage(&ctx);
        std.process.exit(64);
    }

    var ctx = manage.Context{
        .alloc = alloc,
        .io = init.io,
        .env = init.environ_map,
        .arena = init.arena.allocator(),
    };
    const code = manage.dispatch(&ctx, args[1..]) catch |err| blk: {
        if (std.mem.eql(u8, args[1], "config-get") or
            std.mem.eql(u8, args[1], "config-set") or
            std.mem.eql(u8, args[1], "apply-mode") or
            std.mem.eql(u8, args[1], "route-stage"))
        {
            manage.failJson(&ctx, args[1], @errorName(err));
        }
        break :blk 1;
    };
    if (code != 0) std.process.exit(code);
}
