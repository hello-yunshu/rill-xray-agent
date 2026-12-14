//! Unix-socket IPC primitives: SO_PEERCRED extraction, fail-closed UID
//! allowlist, bounded acceptance queue and a bounded thread-pool server.
const std = @import("std");
const util = @import("util.zig");
const linux = std.os.linux;
const fs = @import("fsutil.zig");

pub const Allocator = std.mem.Allocator;
pub const MAX_FRAME_BYTES: usize = 1048576;
/// The Python reference bounds every socket with a 5s timeout; a slow or
/// stalled peer must not pin a worker (or a concurrency slot) forever.
pub const SOCKET_TIMEOUT_SECONDS: i64 = 5;
/// How long shutdown waits for in-flight requests before it reports failure.
pub const DRAIN_TIMEOUT_MS: u64 = 15000;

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
    const rc = std.os.linux.getsockopt(fd, linux.SOL.SOCKET, std.posix.SO.PEERCRED, @ptrCast(&cred), &len);
    if (std.os.linux.errno(rc) != .SUCCESS) return .{};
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
    mutex: util.SpinLock = .{},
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

/// Bound both directions of a connection with SO_RCVTIMEO / SO_SNDTIMEO so a
/// peer that never finishes a frame (or never reads its response) cannot pin
/// a worker thread indefinitely.
fn applySocketTimeouts(fd: std.posix.socket_t) void {
    const tv = std.posix.timeval{
        .sec = SOCKET_TIMEOUT_SECONDS,
        .usec = 0,
    };
    _ = linux.setsockopt(fd, linux.SOL.SOCKET, linux.SO.RCVTIMEO, std.mem.asBytes(&tv), @sizeOf(@TypeOf(tv)));
    _ = linux.setsockopt(fd, linux.SOL.SOCKET, linux.SO.SNDTIMEO, std.mem.asBytes(&tv), @sizeOf(@TypeOf(tv)));
}

const Server = struct {
    alloc: Allocator,
    queue: *BoundedQueue,
    handler: Handler,
    ctx: *anyopaque,
    listen_fd: std.posix.socket_t = -1,
    path: []const u8,
    mutex: util.SpinLock = .{},
    /// Workers currently executing the handler. The Server (and the queue it
    /// points at) may only be freed once this reaches zero.
    active: u64 = 0,
};

const Worker = struct {
    server: *Server,
    fd: std.posix.socket_t,
    creds: Creds,
};

fn workerMain(w: *Worker) void {
    const server = w.server;
    defer w.server.alloc.destroy(w);
    defer workerFinished(server);
    defer w.server.queue.release();
    w.server.handler(w.server.ctx, w.fd, w.creds);
}

fn workerFinished(server: *Server) void {
    server.mutex.lock();
    defer server.mutex.unlock();
    if (server.active > 0) server.active -= 1;
}

fn workerStarted(server: *Server) void {
    server.mutex.lock();
    defer server.mutex.unlock();
    server.active += 1;
}

/// Wait for every running worker to finish, so shutdown never frees the
/// Server / shared service while a handler still references it. Returns false
/// when the drain deadline expires (the caller keeps the process alive and
/// tears down without freeing shared state).
fn drain(server: *Server, timeout_ms: u64) bool {
    const deadline = util.nowMillis() + @as(i64, @intCast(timeout_ms));
    while (true) {
        server.mutex.lock();
        const active = server.active;
        server.mutex.unlock();
        if (active == 0) return true;
        if (util.nowMillis() >= deadline) return false;
        util.sleepMillis(2);
    }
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
    fs.mkdirp(parent) catch {};
    fs.unlink(path);
    const fd = try unixListen(path);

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
        // Stop accepting first, then let every in-flight request finish before
        // the Server (and the shared service it points at) can be freed. A
        // detached worker must never observe freed memory.
        _ = linux.shutdown(fd, linux.SHUT.RDWR);
        const drained = drain(server, DRAIN_TIMEOUT_MS);
        fs.unlink(path);
        if (drained) {
            alloc.destroy(server);
        } else {
            // A handler is still running: leak the Server rather than free it
            // under the worker's feet. The process is exiting anyway.
            std.debug.print("rill-xray-agent: server drain timed out after {d}ms; exiting without freeing shared state\n", .{DRAIN_TIMEOUT_MS});
        }
    }

    while (!stop_requested.load(.acquire)) {
        var poll_fds = [_]linux.pollfd{.{ .fd = fd, .events = linux.POLL.IN, .revents = 0 }};
        const ready = pollOnce(&poll_fds, 250) catch 0;
        if (ready == 0) continue;
        if (poll_fds[0].revents & linux.POLL.IN == 0) continue;
        const conn = acceptOne(fd) catch continue;
        if (stop_requested.load(.acquire)) {
            _ = linux.close(conn);
            break;
        }
        applySocketTimeouts(conn);
        if (!queue.tryAcquire()) {
            const body = "{\"error\":{\"code\":\"serverBusy\",\"message\":\"concurrency limit reached\"},\"ok\":false,\"requestId\":\"unknown\",\"schemaVersion\":3}\n";
            _ = linux.write(conn, body.ptr, body.len);
            _ = linux.close(conn);
            continue;
        }
        const creds = peerCredentials(conn);
        const w = alloc.create(Worker) catch {
            queue.release();
            _ = linux.close(conn);
            continue;
        };
        w.* = .{ .server = server, .fd = conn, .creds = creds };
        workerStarted(server);
        // 1MiB worker stacks: request handling keeps a 64KiB read buffer in
        // readFrame and a 64KiB hash buffer in fileSha256, so 512KiB (the old
        // value) overflowed under Debug/ReleaseSafe safety frames.
        const t = std.Thread.spawn(.{ .stack_size = 1024 * 1024 }, workerMain, .{w}) catch {
            // The worker never started: undo the registration and the slot.
            workerFinished(server);
            queue.release();
            _ = linux.close(conn);
            alloc.destroy(w);
            continue;
        };
        t.detach();
    }
}

fn pollOnce(fds: []linux.pollfd, timeout_ms: i32) !usize {
    const rc = linux.poll(fds.ptr, @intCast(fds.len), timeout_ms);
    switch (linux.errno(rc)) {
        .SUCCESS => return rc,
        .INTR => return 0,
        else => return error.PollFailed,
    }
}

fn acceptOne(fd: linux.fd_t) !linux.socket_t {
    var addr: linux.sockaddr = undefined;
    var len: linux.socklen_t = @sizeOf(linux.sockaddr);
    while (true) {
        const rc = linux.accept4(fd, &addr, &len, linux.SOCK.CLOEXEC);
        switch (linux.errno(rc)) {
            .SUCCESS => return @intCast(rc),
            .INTR => continue,
            else => return error.AcceptFailed,
        }
    }
}

pub fn requestStop() void {
    stop_requested.store(true, .release);
}

fn sockaddrUn(path: []const u8) !linux.sockaddr.un {
    if (path.len >= @sizeOf(@FieldType(linux.sockaddr.un, "path")) - 1) return error.PathTooLong;
    var addr = linux.sockaddr.un{ .family = linux.AF.UNIX, .path = @splat(0) };
    @memcpy(addr.path[0..path.len], path);
    return addr;
}

fn unixListen(path: []const u8) !linux.fd_t {
    const fd = try linuxSocket();
    errdefer _ = linux.close(fd);
    var addr = try sockaddrUn(path);
    const len: linux.socklen_t = @intCast(@offsetOf(linux.sockaddr.un, "path") + path.len + 1);
    if (linux.errno(linux.bind(fd, @ptrCast(&addr), len)) != .SUCCESS) return error.BindFailed;
    _ = linux.fchmodat(linux.AT.FDCWD, (try pathZ(path)), 0o660);
    if (linux.errno(linux.listen(fd, 32)) != .SUCCESS) return error.ListenFailed;
    return fd;
}

pub fn connectUnix(path: []const u8) !linux.fd_t {
    const fd = try linuxSocket();
    errdefer _ = linux.close(fd);
    var addr = try sockaddrUn(path);
    const len: linux.socklen_t = @intCast(@offsetOf(linux.sockaddr.un, "path") + path.len + 1);
    if (linux.errno(linux.connect(fd, @ptrCast(&addr), len)) != .SUCCESS) return error.ConnectFailed;
    return fd;
}

fn linuxSocket() !linux.fd_t {
    const rc = linux.socket(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0);
    switch (linux.errno(rc)) {
        .SUCCESS => return @intCast(rc),
        else => return error.SocketFailed,
    }
}

fn pathZ(path: []const u8) ![*:0]const u8 {
    // Static scratch is unsafe for concurrent use, so allocate one byte buffer
    // per call from the page allocator and hand back the pointer.
    const buf = try std.heap.page_allocator.allocSentinel(u8, path.len, 0);
    @memcpy(buf[0..path.len], path);
    return buf.ptr;
}

fn readSome(fd: linux.fd_t, buf: []u8) !usize {
    while (true) {
        const rc = linux.read(fd, buf.ptr, buf.len);
        switch (linux.errno(rc)) {
            .SUCCESS => return rc,
            .INTR => continue,
            else => return error.Io,
        }
    }
}

fn writeSome(fd: linux.fd_t, bytes: []const u8) !usize {
    while (true) {
        const rc = linux.write(fd, bytes.ptr, bytes.len);
        switch (linux.errno(rc)) {
            .SUCCESS => return rc,
            .INTR => continue,
            else => return error.Io,
        }
    }
}

/// Read one newline-terminated frame (bounded by MAX_FRAME_BYTES).
pub fn readFrame(alloc: Allocator, fd: std.posix.socket_t) ![]u8 {
    var out = std.array_list.Managed(u8).init(alloc);
    var buf: [65536]u8 = undefined;
    while (true) {
        if (std.mem.indexOfScalar(u8, out.items, '\n') != null) break;
        if (out.items.len > MAX_FRAME_BYTES) return error.TooLarge;
        const n = readSome(fd, &buf) catch return error.Io;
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
        const n = writeSome(fd, bytes[off..]) catch return;
        if (n == 0) return;
        off += n;
    }
}

test "peer authorization is fail-closed on missing credentials and on an empty list" {
    const empty = [_]u32{};
    const acl = AccessControl.init(@constCast(&empty));
    // No SO_PEERCRED answer -> deny (never "unknown means allowed").
    try std.testing.expect(!acl.authorize(.{ .pid = 0, .uid = 0, .gid = 0, .available = false }));
    try std.testing.expect(!acl.authorize(.{ .pid = 1, .uid = 0, .gid = 0, .available = true }));
    try std.testing.expect(!acl.writePermitted(null));
    // An allowlist grants exactly its members.
    const list = [_]u32{ 1000, 0 };
    const acl2 = AccessControl.init(@constCast(&list));
    try std.testing.expect(acl2.authorize(.{ .pid = 1, .uid = 1000, .gid = 0, .available = true }));
    try std.testing.expect(!acl2.authorize(.{ .pid = 1, .uid = 1001, .gid = 0, .available = true }));
    try std.testing.expect(!acl2.authorize(.{ .pid = 1, .uid = 1001, .gid = 0, .available = false }));
}

const DrainCtx = struct {
    served: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
};

fn drainHandler(ctx: *anyopaque, fd: std.posix.socket_t, creds: Creds) void {
    _ = creds;
    const c: *DrainCtx = @ptrCast(@alignCast(ctx));
    defer _ = linux.close(fd);
    _ = c.served.fetchAdd(1, .monotonic);
    var buf: [64]u8 = undefined;
    // A stalled peer never sends its frame: the socket timeout must fire and
    // the worker must still exit so shutdown can drain.
    _ = readSome(fd, &buf) catch return;
}

test "shutdown drains in-flight workers instead of freeing the server under them" {
    var tmp = util.TestTmp.init("ipc") catch return error.SkipZigTest;
    defer tmp.deinit();
    const path = try std.fmt.allocPrint(std.testing.allocator, "{s}/rt.sock", .{tmp.pathBuf()});
    defer std.testing.allocator.free(path);
    const queue = try std.testing.allocator.create(BoundedQueue);
    defer std.testing.allocator.destroy(queue);
    queue.* = BoundedQueue.init(4);
    var ctx = DrainCtx{};
    const t = try std.Thread.spawn(.{ .stack_size = 1024 * 1024 }, serve, .{ std.heap.smp_allocator, path, @as(u64, 4), @as(*anyopaque, &ctx), @as(Handler, drainHandler) });
    var waited: usize = 0;
    while (!fs.exists(path) and waited < 2000) : (waited += 10) util.sleepMillis(10);
    try std.testing.expect(fs.exists(path));
    // Connect and stay silent: the handler blocks in readSome until the
    // SO_RCVTIMEO fires.
    const fd = try connectUnix(path);
    util.sleepMillis(100);
    const started = util.nowMillis();
    requestStop();
    t.join();
    const elapsed = util.nowMillis() - started;
    _ = linux.close(fd);
    // The drain waited for the stalled worker, then returned.
    try std.testing.expect(ctx.served.load(.monotonic) == 1);
    try std.testing.expect(elapsed < 12000);
    try std.testing.expect(!fs.exists(path));
    stop_requested.store(false, .release);
}
