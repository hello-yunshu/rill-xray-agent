//! Unix-socket IPC primitives: SO_PEERCRED extraction, fail-closed UID
//! allowlist, bounded acceptance queue and a bounded thread-pool server.
const std = @import("std");
const util = @import("util.zig");

pub const Allocator = std.mem.Allocator;
pub const MAX_FRAME_BYTES: usize = 1048576;

pub const Creds = struct {
    pid: i32 = -1,
    uid: u32 = 0,
    gid: u32 = 0,
    available: bool = false,
};

const Ucred = extern struct {
    pid: i32,
    uid: u32,
    gid: u32,
};

pub fn peerCredentials(fd: std.posix.socket_t) Creds {
    var cred: Ucred = undefined;
    var len: std.posix.socklen_t = @sizeOf(Ucred);
    // std.posix.getsockopt() leaves optlen undefined in Zig 0.14.1, so call the
    // syscall directly with an explicit length.
    const rc = std.os.linux.getsockopt(fd, std.posix.SOL.SOCKET, std.posix.SO.PEERCRED, @ptrCast(&cred), &len);
    if (std.os.linux.E.init(rc) != .SUCCESS) return .{};
    if (len != @sizeOf(Ucred)) return .{};
    return .{ .pid = cred.pid, .uid = cred.uid, .gid = cred.gid, .available = true };
}

pub const AccessControl = struct {
    /// null == explicitly open (tests only); never derived from an empty list.
    allowed: ?[]u32,

    pub fn init(allowed: ?[]u32) AccessControl {
        return .{ .allowed = allowed };
    }

    pub fn authorize(self: AccessControl, creds: Creds) bool {
        if (self.allowed == null) return true;
        if (!creds.available) return false;
        for (self.allowed.?) |uid| {
            if (uid == creds.uid) return true;
        }
        return false;
    }

    pub fn writePermitted(self: AccessControl, uid: ?u32) bool {
        if (self.allowed == null) return true;
        const u = uid orelse return false;
        for (self.allowed.?) |allowed| if (allowed == u) return true;
        return false;
    }

    pub fn describe(self: AccessControl, alloc: Allocator) !util.Value {
        var o = util.objAlloc(alloc);
        try util.putStr(&o, "mode", if (self.allowed == null) "open" else "allowlist");
        var arr = util.arrAlloc(alloc);
        if (self.allowed) |list| {
            const sorted = try alloc.dupe(u32, list);
            std.mem.sort(u32, sorted, {}, std.sort.asc(u32));
            for (sorted) |uid| try util.append(&arr, .{ .integer = uid });
        }
        try util.put(&o, "allowedUids", arr);
        return o;
    }
};

pub const BoundedQueue = struct {
    mutex: std.Thread.Mutex = .{},
    capacity: u64,
    active: u64 = 0,
    rejected: u64 = 0,

    pub fn init(capacity: u64) BoundedQueue {
        return .{ .capacity = capacity };
    }

    pub fn tryAcquire(self: *BoundedQueue) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.active < self.capacity) {
            self.active += 1;
            return true;
        }
        self.rejected += 1;
        return false;
    }

    pub fn release(self: *BoundedQueue) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.active > 0) self.active -= 1;
    }

    pub fn available(self: *BoundedQueue) u64 {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.capacity - self.active;
    }

    pub fn metrics(self: *BoundedQueue, alloc: Allocator) !util.Value {
        self.mutex.lock();
        defer self.mutex.unlock();
        var o = util.objAlloc(alloc);
        try util.putInt(&o, "capacity", @intCast(self.capacity));
        try util.putInt(&o, "activeConnections", @intCast(self.active));
        try util.putInt(&o, "rejectedConnections", @intCast(self.rejected));
        try util.putInt(&o, "availableSlots", @intCast(self.capacity - self.active));
        return o;
    }
};

pub const Handler = *const fn (ctx: *anyopaque, fd: std.posix.socket_t, creds: Creds) void;

const Server = struct {
    alloc: Allocator,
    queue: *BoundedQueue,
    handler: Handler,
    ctx: *anyopaque,
    listen_fd: std.posix.socket_t = -1,
    path: []const u8,
};

const Worker = struct {
    server: *Server,
    fd: std.posix.socket_t,
    creds: Creds,
};

fn workerMain(w: *Worker) void {
    defer w.server.alloc.destroy(w);
    defer w.server.queue.release();
    w.server.handler(w.server.ctx, w.fd, w.creds);
}

/// Process-wide stop request. A PID1 in a container ignores signals whose
/// disposition is "default", so the runtime must install a handler; that
/// handler can only perform async-signal-safe work, hence a lock-free atomic
/// store. The poll below wakes within 1s and then unwinds normally (the
/// deferred cleanup removes the socket).
var stop_requested = std.atomic.Value(bool).init(false);

pub fn serve(alloc: Allocator, path: []const u8, capacity: u64, ctx: *anyopaque, handler: Handler) !void {
    const queue = try alloc.create(BoundedQueue);
    queue.* = BoundedQueue.init(capacity);
    defer alloc.destroy(queue);
    return serveWithQueue(alloc, path, queue, ctx, handler);
}

pub fn serveWithQueue(alloc: Allocator, path: []const u8, queue: *BoundedQueue, ctx: *anyopaque, handler: Handler) !void {
    const parent = std.fs.path.dirname(path) orelse ".";
    try std.fs.cwd().makePath(parent);
    std.fs.cwd().deleteFile(path) catch {};
    const addr = try std.net.Address.initUnix(path);
    const fd = try std.posix.socket(std.posix.AF.UNIX, std.posix.SOCK.STREAM | std.posix.SOCK.CLOEXEC, 0);
    defer std.posix.close(fd);
    try std.posix.bind(fd, &addr.any, addr.getOsSockLen());
    std.posix.fchmodat(std.posix.AT.FDCWD, path, 0o660, 0) catch {};
    try std.posix.listen(fd, 32);

    const server = try alloc.create(Server);
    server.* = .{
        .alloc = alloc,
        .queue = queue,
        .handler = handler,
        .ctx = ctx,
        .listen_fd = fd,
        .path = try alloc.dupe(u8, path),
    };
    defer {
        std.fs.cwd().deleteFile(path) catch {};
        alloc.destroy(server);
    }

    while (!stop_requested.load(.acquire)) {
        var poll_fds = [_]std.posix.pollfd{.{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 }};
        const ready = std.posix.poll(&poll_fds, 1000) catch 0;
        if (ready == 0) continue;
        if (poll_fds[0].revents & std.posix.POLL.IN == 0) continue;
        const conn = std.posix.accept(fd, null, null, std.posix.SOCK.CLOEXEC) catch continue;
        if (stop_requested.load(.acquire)) {
            std.posix.close(conn);
            break;
        }
        if (!queue.tryAcquire()) {
            const body = "{\"error\":{\"code\":\"serverBusy\",\"message\":\"concurrency limit reached\"},\"ok\":false,\"requestId\":\"unknown\",\"schemaVersion\":3}\n";
            _ = std.posix.write(conn, body) catch 0;
            std.posix.close(conn);
            continue;
        }
        const creds = peerCredentials(conn);
        const w = alloc.create(Worker) catch {
            queue.release();
            std.posix.close(conn);
            continue;
        };
        w.* = .{ .server = server, .fd = conn, .creds = creds };
        // 1MiB worker stacks: request handling keeps a 64KiB read buffer in
        // readFrame and a 64KiB hash buffer in fileSha256, so 512KiB (the old
        // value) overflowed under Debug/ReleaseSafe safety frames.
        const t = std.Thread.spawn(.{ .stack_size = 1024 * 1024 }, workerMain, .{w}) catch {
            queue.release();
            std.posix.close(conn);
            alloc.destroy(w);
            continue;
        };
        t.detach();
    }
}

pub fn requestStop() void {
    stop_requested.store(true, .release);
}

/// Read one newline-terminated frame (bounded by MAX_FRAME_BYTES).
pub fn readFrame(alloc: Allocator, fd: std.posix.socket_t) ![]u8 {
    var out = std.ArrayList(u8).init(alloc);
    var buf: [65536]u8 = undefined;
    while (true) {
        if (std.mem.indexOfScalar(u8, out.items, '\n') != null) break;
        if (out.items.len > MAX_FRAME_BYTES) return error.TooLarge;
        const n = std.posix.read(fd, &buf) catch return error.Io;
        if (n == 0) break;
        try out.appendSlice(buf[0..n]);
    }
    if (out.items.len > MAX_FRAME_BYTES) return error.TooLarge;
    if (std.mem.indexOfScalar(u8, out.items, '\n')) |idx| return alloc.dupe(u8, out.items[0..idx]);
    return out.toOwnedSlice();
}

pub fn writeFrame(fd: std.posix.socket_t, bytes: []const u8) void {
    var off: usize = 0;
    while (off < bytes.len) {
        const n = std.posix.write(fd, bytes[off..]) catch return;
        if (n == 0) return;
        off += n;
    }
}
