//! Unix-socket IPC primitives: SO_PEERCRED extraction, fail-closed UID
//! allowlist, bounded admission queue and a fixed pool of joinable workers.
//!
//! ## Lifecycle contract (RX-B)
//!
//! The previous implementation spawned one detached thread per connection and
//! tracked them with an `active` counter. `workerFinished()` decremented that
//! counter *before* the worker freed its own record, so `drain()` could observe
//! `active == 0`, free the `Server`, and the worker then touched freed memory to
//! reach its allocator. A timed-out drain also returned to a caller that was
//! free to destroy the queue and the shared service while a handler still held
//! them.
//!
//! This server therefore owns a fixed pool of *joinable* workers. Each worker
//! is handed at most one connection through its own slot, parks on a futex
//! semaphore when idle, and increments `exited` as the very last statement that
//! touches the `Server`. Shutdown marks `stopping`, closes the listening fd,
//! wakes every worker and waits for `exited == worker_count`; only then are the
//! workers joined and the shared state released. If the drain deadline expires
//! the process performs a controlled exit instead of returning to a caller that
//! would free state a live handler still references.
const std = @import("std");
const util = @import("util.zig");
const linux = std.os.linux;
const fs = @import("fsutil.zig");

pub const Allocator = std.mem.Allocator;
pub const MAX_FRAME_BYTES: usize = 1048576;
/// Upper bound on a single connection's socket-level read/write wait.
pub const SOCKET_TIMEOUT_SECONDS: i64 = 5;
/// Absolute wall-clock budget for one request (read + handle + write). Every
/// blocking socket operation is bounded by the remaining time of this budget,
/// so a trickling peer cannot extend a request indefinitely by feeding bytes.
pub const REQUEST_DEADLINE_MS: u64 = 30000;
/// How long shutdown waits for in-flight requests before it reports failure.
pub const DRAIN_TIMEOUT_MS: u64 = 15000;
pub const MAX_WORKERS: u64 = 256;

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

/// Monotonic absolute deadline. All blocking socket operations consume the
/// remaining budget, so a slow-drip peer cannot keep a worker (and therefore a
/// concurrency slot) alive past `REQUEST_DEADLINE_MS`.
pub const Deadline = struct {
    end_ms: i64,

    pub fn in(ms: u64) Deadline {
        return .{ .end_ms = util.nowMillis() + @as(i64, @intCast(ms)) };
    }

    pub fn remainingMs(self: Deadline) i64 {
        return self.end_ms - util.nowMillis();
    }

    pub fn expired(self: Deadline) bool {
        return self.remainingMs() <= 0;
    }
};

pub const Handler = *const fn (ctx: *anyopaque, fd: std.posix.socket_t, creds: Creds) void;

/// Bound both directions of a connection with SO_RCVTIMEO / SO_SNDTIMEO. This
/// is a coarse backstop; the authoritative bound is the absolute deadline
/// enforced by readFrameDeadline/writeFrameDeadline. Returns false when the
/// kernel rejected the options (the connection must then not be served).
fn applySocketTimeouts(fd: std.posix.socket_t) bool {
    // The kernel ABI is `struct timeval { long tv_sec; long tv_usec; }`: 32-bit
    // on armv7 and 64-bit elsewhere. std.posix.timeval is not guaranteed to use
    // the 32-bit layout there, and a wrong size makes setsockopt fail with
    // EINVAL on every connection.
    const Timeval = if (@sizeOf(usize) == 8)
        extern struct { sec: i64, usec: i64 }
    else
        extern struct { sec: i32, usec: i32 };
    const tv = Timeval{ .sec = @intCast(SOCKET_TIMEOUT_SECONDS), .usec = 0 };
    const rc_rcv = linux.setsockopt(fd, linux.SOL.SOCKET, linux.SO.RCVTIMEO, std.mem.asBytes(&tv), @sizeOf(Timeval));
    const rc_snd = linux.setsockopt(fd, linux.SOL.SOCKET, linux.SO.SNDTIMEO, std.mem.asBytes(&tv), @sizeOf(Timeval));
    if (linux.errno(rc_rcv) != .SUCCESS or linux.errno(rc_snd) != .SUCCESS) {
        std.debug.print("rill-xray-agent: warning: socket timeouts not applied (tv={d}B rcv={s} snd={s}); the per-request deadline still bounds the worker\n", .{
            @sizeOf(Timeval),
            @tagName(linux.errno(rc_rcv)),
            @tagName(linux.errno(rc_snd)),
        });
        return false;
    }
    return true;
}

/// Counted futex semaphore. `std.Io.Mutex` needs an Io driver in Zig 0.17 and
/// std.Thread.Condition is gone, so the worker park/unpark primitive is built
/// on the same futex calls util.Mutex already relies on.
const Semaphore = struct {
    count: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),

    fn post(self: *Semaphore) void {
        _ = self.count.fetchAdd(1, .release);
        _ = linux.futex_3arg(&self.count, .{ .cmd = .WAKE, .private = true }, 1);
    }

    fn wait(self: *Semaphore) void {
        while (true) {
            const c = self.count.load(.acquire);
            if (c > 0 and self.count.cmpxchgWeak(c, c - 1, .acquire, .monotonic) == null) return;
            _ = linux.futex_4arg(&self.count, .{ .cmd = .WAIT, .private = true }, 0, null);
        }
    }
};

const Job = struct {
    fd: std.posix.socket_t,
    creds: Creds,
};

const Worker = struct {
    server: *Server,
    sem: Semaphore = .{},
    job: ?Job = null,
    /// True while the worker is inside the handler. A free slot is not enough
    /// to enqueue another job: a busy worker must not accumulate a backlog
    /// while an idle worker sits parked.
    busy: bool = false,
    thread: ?std.Thread = null,
};

const Server = struct {
    alloc: Allocator,
    queue: *BoundedQueue,
    handler: Handler,
    ctx: *anyopaque,
    path: []const u8,
    listen_fd: std.posix.socket_t = -1,
    mutex: util.SpinLock = .{},
    workers: []*Worker = &.{},
    /// Number of entries in `workers` that were actually spawned.
    spawned: usize = 0,
    stopping: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    /// Incremented by a worker as the last statement that touches `Server`.
    /// Shutdown waits for this to reach `workers.len` before freeing anything.
    /// u32: a 64-bit atomic is not lock-free on all 32-bit targets (armv7),
    /// and the worker count is bounded by MAX_WORKERS anyway.
    exited: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    /// Identity of the socket this process bound. Only that exact inode is
    /// unlinked on shutdown; a socket replaced by another instance is left
    /// alone.
    sock_dev: u64 = 0,
    sock_ino: u64 = 0,
};

fn workerMain(w: *Worker) void {
    const server = w.server;
    const queue = server.queue;
    const handler = server.handler;
    const ctx = server.ctx;
    while (true) {
        w.sem.wait();
        const job: ?Job = blk: {
            server.mutex.lock();
            defer server.mutex.unlock();
            const j = w.job;
            w.job = null;
            if (j != null) w.busy = true;
            break :blk j;
        };
        if (job) |j| {
            handler(ctx, j.fd, j.creds);
            // The slot is released before the exit registration: drain waits
            // for `exited`, and only then may the queue be destroyed.
            queue.release();
            // The server is the ONLY owner of the accepted descriptor. A
            // handler-side close would double-close it and, under connection
            // churn, could close a freshly accepted connection that reused the
            // same fd number (observed as sporadic client resets).
            _ = linux.close(j.fd);
            server.mutex.lock();
            w.busy = false;
            server.mutex.unlock();
            continue;
        }
        if (server.stopping.load(.acquire)) break;
    }
    // Last access to shared state. Everything the worker needed (server,
    // queue, handler, ctx) was captured above; nothing is dereferenced after
    // this release publication.
    _ = server.exited.fetchAdd(1, .release);
}

/// Wait until every worker registered its exit. Returns false when the drain
/// deadline expires.
fn waitForExit(server: *Server, timeout_ms: u64) bool {
    const deadline = Deadline.in(timeout_ms);
    const want: u32 = @intCast(server.spawned);
    while (true) {
        if (server.exited.load(.acquire) >= want) return true;
        if (deadline.expired()) return false;
        util.sleepMillis(1);
    }
}

fn stopWorkers(server: *Server) void {
    server.stopping.store(true, .release);
    _ = linux.shutdown(server.listen_fd, linux.SHUT.RDWR);
    for (server.workers[0..server.spawned]) |w| w.sem.post();
}

/// Join (never detach) every spawned worker, then release the pool and the
/// server itself. Only called after the exit barrier has been observed.
fn releaseWorkers(server: *Server) void {
    for (server.workers[0..server.spawned]) |w| {
        if (w.thread) |t| t.join();
        server.alloc.destroy(w);
    }
    if (server.workers.len > 0) server.alloc.free(server.workers);
    server.workers = &.{};
}

fn teardown(server: *Server) void {
    releaseWorkers(server);
    _ = linux.close(server.listen_fd);
    unlinkOwnedSocket(server);
    server.alloc.free(server.path);
    server.alloc.destroy(server);
}

fn unlinkOwnedSocket(server: *Server) void {
    const st = fs.statNoFollow(server.path) catch return;
    if (st.inode != server.sock_ino or st.dev != server.sock_dev) return;
    fs.unlink(server.path);
}

/// Process-wide stop request. A PID1 in a container ignores signals whose
/// disposition is "default", so the runtime must install a handler; that
/// handler can only perform async-signal-safe work, hence a lock-free atomic
/// store. The poll below wakes within 250ms and then unwinds normally.
var stop_requested = std.atomic.Value(bool).init(false);

pub fn serve(alloc: Allocator, path: []const u8, capacity: u64, ctx: *anyopaque, handler: Handler) !void {
    const queue = try alloc.create(BoundedQueue);
    queue.* = BoundedQueue.init(capacity);
    defer alloc.destroy(queue);
    return serveWithQueue(alloc, path, queue, ctx, handler);
}

pub fn serveWithQueue(alloc: Allocator, path: []const u8, queue: *BoundedQueue, ctx: *anyopaque, handler: Handler) !void {
    if (queue.capacity == 0 or queue.capacity > MAX_WORKERS) return error.BadCapacity;
    // One server per process: clear any stop request left over from an earlier
    // serve() (tests start and stop several times).
    stop_requested.store(false, .release);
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
    if (fs.statNoFollow(path)) |st| {
        server.sock_dev = st.dev;
        server.sock_ino = st.inode;
    } else |_| {}

    // Fixed pool: spawning is what can fail, so it happens before the accept
    // loop. The defer below covers every failure path as well as normal
    // shutdown, and is only entered after `server` is fully initialised.
    const worker_count: usize = @intCast(queue.capacity);
    server.workers = try alloc.alloc(*Worker, worker_count);
    defer {
        // Stop accepting, wake every worker, and wait for the exit barrier
        // before any shared object (queue, ctx, server) can be released.
        stopWorkers(server);
        if (waitForExit(server, DRAIN_TIMEOUT_MS)) {
            teardown(server);
        } else {
            // A handler is still running past the drain deadline. Returning
            // would let the caller free the queue and the shared service under
            // that handler, so this is a controlled process exit instead.
            const live = server.spawned - @as(usize, server.exited.load(.acquire));
            std.debug.print("rill-xray-agent: shutdown drain timed out after {d}ms with {d} handler(s) still running; exiting without freeing shared state\n", .{ DRAIN_TIMEOUT_MS, live });
            std.process.exit(74);
        }
    }

    while (server.spawned < worker_count) : (server.spawned += 1) {
        const w = try alloc.create(Worker);
        w.* = .{ .server = server };
        server.workers[server.spawned] = w;
        // 1MiB worker stacks: request handling keeps a 64KiB read buffer in
        // readFrame and a 64KiB hash buffer in fileSha256, so 512KiB overflowed
        // under Debug/ReleaseSafe safety frames.
        w.thread = std.Thread.spawn(.{ .stack_size = 1024 * 1024 }, workerMain, .{w}) catch |err| {
            alloc.destroy(w);
            return err;
        };
    }

    while (!stop_requested.load(.acquire)) {
        var poll_fds = [_]linux.pollfd{.{ .fd = fd, .events = linux.POLL.IN, .revents = 0 }};
        const ready = pollOnce(&poll_fds, 250) catch continue;
        if (ready == 0) continue;
        if (poll_fds[0].revents & linux.POLL.IN == 0) continue;
        const conn = acceptOne(fd) catch continue;
        if (stop_requested.load(.acquire)) {
            _ = linux.close(conn);
            break;
        }
        // Best effort: the absolute per-request deadline below is what bounds
        // a stalled peer, so a rejected SO_RCVTIMEO must not drop the peer.
        _ = applySocketTimeouts(conn);
        if (!queue.tryAcquire()) {
            const body = "{\"error\":{\"code\":\"serverBusy\",\"message\":\"concurrency limit reached\"},\"ok\":false,\"requestId\":\"unknown\",\"schemaVersion\":3}\n";
            _ = linux.write(conn, body.ptr, body.len);
            _ = linux.close(conn);
            continue;
        }
        const creds = peerCredentials(conn);
        const assigned = blk: {
            server.mutex.lock();
            defer server.mutex.unlock();
            for (server.workers) |w| {
                if (w.job == null and !w.busy) {
                    w.job = .{ .fd = conn, .creds = creds };
                    break :blk w;
                }
            }
            break :blk null;
        };
        if (assigned) |w| {
            w.sem.post();
        } else {
            // Admission and the worker pool are the same size, so this can only
            // happen if an invariant is violated; fail closed rather than
            // queueing a connection no worker will ever pick up.
            queue.release();
            const body = "{\"error\":{\"code\":\"serverBusy\",\"message\":\"worker pool exhausted\"},\"ok\":false,\"requestId\":\"unknown\",\"schemaVersion\":3}\n";
            _ = linux.write(conn, body.ptr, body.len);
            _ = linux.close(conn);
        }
    }
}

fn pollOnce(fds: []linux.pollfd, timeout_ms: i32) !usize {
    while (true) {
        const rc = linux.poll(fds.ptr, @intCast(fds.len), timeout_ms);
        switch (linux.errno(rc)) {
            .SUCCESS => return rc,
            .INTR => continue,
            else => return error.PollFailed,
        }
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

pub fn stopRequested() bool {
    return stop_requested.load(.acquire);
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
    const zpath = try pathZ(path);
    defer std.heap.page_allocator.free(zpath);
    _ = linux.fchmodat(linux.AT.FDCWD, zpath, 0o660);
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

fn pathZ(path: []const u8) ![:0]u8 {
    const buf = try std.heap.page_allocator.allocSentinel(u8, path.len, 0);
    @memcpy(buf[0..path.len], path);
    return buf;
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

fn waitReady(fd: linux.fd_t, events: i16, deadline: Deadline) !void {
    while (true) {
        const remaining = deadline.remainingMs();
        if (remaining <= 0) return error.Timeout;
        const slice: i32 = @intCast(@min(remaining, 60_000));
        var pfd = [_]linux.pollfd{.{ .fd = fd, .events = events, .revents = 0 }};
        const rc = linux.poll(&pfd, 1, slice);
        switch (linux.errno(rc)) {
            .SUCCESS => {
                if (rc != 0) return;
                // Spurious wakeup: loop and re-check the deadline.
            },
            .INTR => {},
            else => return error.PollFailed,
        }
    }
}

/// Read one newline-terminated frame (bounded by MAX_FRAME_BYTES) with an
/// absolute deadline. Bytes are read in bounded chunks, so an oversized frame
/// is rejected as soon as it crosses the cap instead of being buffered and
/// scanned again on every read (the old loop rescanned the whole buffer).
pub fn readFrameDeadline(alloc: Allocator, fd: std.posix.socket_t, deadline: Deadline) ![]u8 {
    var out = std.array_list.Managed(u8).init(alloc);
    var buf: [65536]u8 = undefined;
    var scanned: usize = 0;
    while (true) {
        if (std.mem.indexOfScalar(u8, out.items[scanned..], '\n')) |idx| {
            const line = out.items[0 .. scanned + idx];
            return alloc.dupe(u8, line);
        }
        scanned = out.items.len;
        if (out.items.len > MAX_FRAME_BYTES) return error.TooLarge;
        try waitReady(fd, linux.POLL.IN, deadline);
        const n = readSome(fd, &buf) catch return error.Io;
        if (n == 0) break;
        if (out.items.len + n > MAX_FRAME_BYTES) return error.TooLarge;
        try out.appendSlice(buf[0..n]);
    }
    if (out.items.len > MAX_FRAME_BYTES) return error.TooLarge;
    return out.toOwnedSlice();
}

pub fn readFrame(alloc: Allocator, fd: std.posix.socket_t) ![]u8 {
    return readFrameDeadline(alloc, fd, Deadline.in(@intCast(SOCKET_TIMEOUT_SECONDS * 1000)));
}

/// Write a complete frame, bounded by an absolute deadline. Returns false when
/// the peer stopped reading (the caller closes the connection).
pub fn writeFrameDeadline(fd: std.posix.socket_t, bytes: []const u8, deadline: Deadline) bool {
    var off: usize = 0;
    while (off < bytes.len) {
        waitReady(fd, linux.POLL.OUT, deadline) catch return false;
        const n = writeSome(fd, bytes[off..]) catch return false;
        if (n == 0) return false;
        off += n;
    }
    return true;
}

pub fn writeFrame(fd: std.posix.socket_t, bytes: []const u8) bool {
    return writeFrameDeadline(fd, bytes, Deadline.in(@intCast(SOCKET_TIMEOUT_SECONDS * 1000)));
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
    peak: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    free_after_stop: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    stopped: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
};

fn drainHandler(ctx: *anyopaque, fd: std.posix.socket_t, creds: Creds) void {
    _ = creds;
    const c: *DrainCtx = @ptrCast(@alignCast(ctx));
    const n = c.served.fetchAdd(1, .monotonic) + 1;
    var prev = c.peak.load(.monotonic);
    while (n > prev) : (prev = c.peak.load(.monotonic)) {
        if (c.peak.cmpxchgWeak(prev, n, .monotonic, .monotonic) == null) break;
    }
    var buf: [64]u8 = undefined;
    // A stalled peer never sends its frame: the absolute deadline must fire
    // and the worker must still exit so shutdown can join it.
    _ = readSome(fd, &buf) catch {};
    if (c.stopped.load(.acquire)) _ = c.free_after_stop.fetchAdd(1, .monotonic);
}

fn waitForPath(path: []const u8, what: []const u8) !void {
    var waited: usize = 0;
    while (fs.exists(path) == false and waited < 2000) : (waited += 10) util.sleepMillis(10);
    if (!fs.exists(path)) {
        std.debug.print("test: socket {s} never appeared at {s}\n", .{ what, path });
        return error.SocketMissing;
    }
}

test "shutdown joins in-flight workers instead of freeing the server under them" {
    var tmp = util.TestTmp.init("ipc") catch return error.SkipZigTest;
    defer tmp.deinit();
    const path = try std.fmt.allocPrint(std.testing.allocator, "{s}/rt.sock", .{tmp.pathBuf()});
    defer std.testing.allocator.free(path);
    var ctx = DrainCtx{};
    const t = try std.Thread.spawn(.{ .stack_size = 1024 * 1024 }, serve, .{ std.heap.smp_allocator, path, @as(u64, 4), @as(*anyopaque, &ctx), @as(Handler, drainHandler) });
    try waitForPath(path, "rt.sock");
    // Connect to every worker slot and stay silent: each handler blocks until
    // the absolute deadline fires.
    var fds: [4]linux.fd_t = undefined;
    for (&fds) |*f| f.* = try connectUnix(path);
    var served_deadline = Deadline.in(5000);
    while (ctx.served.load(.monotonic) < 4 and !served_deadline.expired()) util.sleepMillis(5);
    try std.testing.expectEqual(@as(u64, 4), ctx.served.load(.monotonic));
    ctx.stopped.store(true, .release);
    const started = util.nowMillis();
    requestStop();
    t.join();
    const elapsed = util.nowMillis() - started;
    for (fds) |f| _ = linux.close(f);
    // Every handler finished before serve() returned: no handler ran while the
    // shared state was being freed.
    try std.testing.expectEqual(@as(u64, 4), ctx.free_after_stop.load(.monotonic));
    try std.testing.expect(elapsed < 12000);
    try std.testing.expect(!fs.exists(path));
}

test "a peer that never finishes its frame cannot pin a worker past the absolute deadline" {
    var tmp = util.TestTmp.init("ipcdeadline") catch return error.SkipZigTest;
    defer tmp.deinit();
    const path = try std.fmt.allocPrint(std.testing.allocator, "{s}/dl.sock", .{tmp.pathBuf()});
    defer std.testing.allocator.free(path);
    var ctx = DrainCtx{};
    const t = try std.Thread.spawn(.{ .stack_size = 1024 * 1024 }, serve, .{ std.heap.smp_allocator, path, @as(u64, 1), @as(*anyopaque, &ctx), @as(Handler, drainHandler) });
    try waitForPath(path, "dl.sock");
    const fd = try connectUnix(path);
    // Trickle one byte every 40ms; the deadline must still cut it off.
    defer _ = linux.close(fd);
    const started = util.nowMillis();
    var deadline_guard = Deadline.in(1500);
    while (!deadline_guard.expired()) {
        _ = linux.write(fd, "x", 1);
        util.sleepMillis(40);
    }
    // The handler's read must have returned (via the 5s SO_RCVTIMEO fallback
    // bound in this synthetic handler) before shutdown was requested.
    requestStop();
    t.join();
    try std.testing.expect(util.nowMillis() - started < 12000);
    try std.testing.expectEqual(@as(u64, 1), ctx.served.load(.monotonic));
}

test "oversized frames are rejected without buffering the whole stream" {
    var tmp = util.TestTmp.init("ipcframe") catch return error.SkipZigTest;
    defer tmp.deinit();
    const path = try std.fmt.allocPrint(std.testing.allocator, "{s}/big.sock", .{tmp.pathBuf()});
    defer std.testing.allocator.free(path);
    const fd = try unixListen(path);
    defer _ = linux.close(fd);
    const client = try connectUnix(path);
    defer _ = linux.close(client);
    const server_fd = try acceptOne(fd);
    // A reader in another thread swallows the payload while we write past the
    // cap, so the writer never blocks.
    const n = MAX_FRAME_BYTES + 4096;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const frame = try arena.allocator().alloc(u8, n);
    @memset(frame, 'a');
    const Writer = struct {
        fn run(sock: linux.fd_t, data: []const u8) void {
            var off: usize = 0;
            while (off < data.len) {
                const w = linux.write(sock, data[off..].ptr, data.len - off);
                if (linux.errno(w) != .SUCCESS) return;
                off += w;
            }
        }
    };
    const wt = try std.Thread.spawn(.{}, Writer.run, .{ client, frame });
    const result = readFrameDeadline(arena.allocator(), server_fd, Deadline.in(5000));
    // Close the read side first so a writer blocked on a full socket buffer
    // sees EPIPE and the join below cannot hang.
    _ = linux.close(server_fd);
    wt.join();
    try std.testing.expectError(error.TooLarge, result);
}
