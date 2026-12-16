//! Fail-closed filesystem layer for the native runtime.
//!
//! Zig 0.17 removed the synchronous `std.fs.File` / `std.fs.Dir` API in favour
//! of the Io interface. This runtime is a synchronous Linux daemon, so instead
//! of threading an Io instance through every call it uses the raw Linux
//! syscalls (`std.os.linux`) directly. That keeps the security properties the
//! port needs:
//!
//!   * O_NOFOLLOW on every open of a security-relevant path (no lstat/open
//!     race: the kernel makes the symlink decision atomically with the open),
//!   * the opened descriptor is type-checked (regular file / directory) before
//!     it is used,
//!   * "absent" and "cannot inspect" are distinct errors, so an unreadable
//!     directory is never mistaken for an empty one,
//!   * writes are temp+fsync+rename+dir-fsync and fsync failures propagate.
const std = @import("std");
const util = @import("util.zig");

pub const Allocator = std.mem.Allocator;
const linux = std.os.linux;
const AT = linux.AT;

/// statx masks. The packed field access on `linux.STATX` is not usable in
/// 0.17, so the "basic stats" mask (STATX_BASIC_STATS) is bit-cast directly.
const STATX_BASIC: linux.STATX = @bitCast(@as(u32, 0x7ff));
const STATX_TYPE_ONLY: linux.STATX = @bitCast(@as(u32, 0x1));
const LOCK_SH: i32 = 1;
const LOCK_EX: i32 = 2;
const LOCK_NB: i32 = 4;
const LOCK_UN: i32 = 8;

pub const FsError = error{
    UnsafePath,
    SymlinkRejected,
    NotRegular,
    FileNotFound,
    AccessDenied,
    NotDir,
    SymLinkLoop,
    PathAlreadyExists,
    Io,
};

fn errnoToFs(e: linux.E) FsError {
    return switch (e) {
        .ACCES, .PERM => FsError.AccessDenied,
        .NOENT => FsError.FileNotFound,
        .NOTDIR => FsError.NotDir,
        .LOOP => FsError.SymLinkLoop,
        .EXIST => FsError.PathAlreadyExists,
        .ISDIR => FsError.NotRegular,
        .NAMETOOLONG => FsError.Io,
        else => FsError.Io,
    };
}

const max_path = 4096;

fn pathZ(path: []const u8, buf: *[max_path]u8) FsError![*:0]const u8 {
    if (path.len + 1 > buf.len) return FsError.Io;
    @memcpy(buf[0..path.len], path);
    buf[path.len] = 0;
    return @ptrCast(buf);
}

pub fn mkdirp(path: []const u8) !void {
    if (path.len == 0) return;
    var i: usize = 1;
    while (i <= path.len) : (i += 1) {
        if (i != path.len and path[i] != '/') continue;
        const partial = path[0..i];
        var buf: [max_path]u8 = undefined;
        const z = try pathZ(partial, &buf);
        const rc = linux.mkdirat(AT.FDCWD, z, 0o755);
        switch (linux.errno(rc)) {
            .SUCCESS, .EXIST => {},
            .NOENT => {}, // parent handled by the next iteration
            else => |e| return errnoToFs(e),
        }
    }
}

pub fn dirname(path: []const u8) []const u8 {
    return std.fs.path.dirname(path) orelse ".";
}

pub fn join(alloc: Allocator, parts: []const []const u8) ![]u8 {
    return std.fs.path.join(alloc, parts);
}

// ------------------------------------------------------------------ stat

pub const Stat = struct {
    size: u64,
    mode: u32,
    uid: u32,
    nlink: u64,
    /// Device/inode identity: used to prove that a path still refers to the
    /// exact object this process created (e.g. its own listening socket)
    /// instead of one replaced by another instance.
    dev: u64 = 0,
    inode: u64 = 0,
};

fn devOf(st: linux.Statx) u64 {
    return (@as(u64, st.dev_major) << 32) | @as(u64, st.dev_minor);
}

fn statx(path: []const u8, flags: u32) FsError!linux.Statx {
    var buf: [max_path]u8 = undefined;
    const z = try pathZ(path, &buf);
    var st: linux.Statx = std.mem.zeroes(linux.Statx);
    const rc = linux.statx(AT.FDCWD, z, flags, STATX_BASIC, &st);
    switch (linux.errno(rc)) {
        .SUCCESS => return st,
        else => |e| return errnoToFs(e),
    }
}

pub const STATX_NOFOLLOW: u32 = AT.SYMLINK_NOFOLLOW;

pub fn statNoFollow(path: []const u8) !Stat {
    const st = try statx(path, STATX_NOFOLLOW);
    return .{ .size = st.size, .mode = st.mode, .uid = st.uid, .nlink = st.nlink, .dev = devOf(st), .inode = st.ino };
}

/// Stat that distinguishes "absent" (null) from "cannot inspect" (error).
/// A permission denial, I/O error or unsafe path is never reported as missing:
/// a missing secure file and an unreadable secure file are different security
/// states.
pub fn statTry(path: []const u8) !?Stat {
    const st = statx(path, STATX_NOFOLLOW) catch |err| switch (err) {
        FsError.FileNotFound => return null,
        else => return err,
    };
    return .{ .size = st.size, .mode = st.mode, .uid = st.uid, .nlink = st.nlink, .dev = devOf(st), .inode = st.ino };
}

pub fn existsStrict(path: []const u8) !bool {
    return (try statTry(path)) != null;
}

/// Stat an already-open descriptor. Used with `fdSha256`: the type, size and
/// digest then all describe one object, so a rename/symlink swap between a path
/// stat and a path re-open cannot be used to pass verification with one file
/// and report another.
pub fn fdStat(f: Fd) FsError!Stat {
    var st: linux.Statx = std.mem.zeroes(linux.Statx);
    const rc = linux.statx(f.fd, "", linux.AT.EMPTY_PATH, STATX_BASIC, &st);
    switch (linux.errno(rc)) {
        .SUCCESS => return .{ .size = st.size, .mode = st.mode, .uid = st.uid, .nlink = st.nlink, .dev = devOf(st), .inode = st.ino },
        else => |e| return errnoToFs(e),
    }
}

// ------------------------------------------------------------------- open

pub const Fd = struct {
    fd: linux.fd_t,

    pub fn close(self: Fd) void {
        _ = linux.close(self.fd);
    }

    pub fn read(self: Fd, buf: []u8) FsError!usize {
        const rc = linux.read(self.fd, buf.ptr, buf.len);
        switch (linux.errno(rc)) {
            .SUCCESS => return rc,
            else => |e| return errnoToFs(e),
        }
    }

    pub fn readAll(self: Fd, buf: []u8) FsError!usize {
        var off: usize = 0;
        while (off < buf.len) {
            const n = try self.read(buf[off..]);
            if (n == 0) break;
            off += n;
        }
        return off;
    }

    pub fn writeAll(self: Fd, bytes: []const u8) FsError!void {
        var off: usize = 0;
        while (off < bytes.len) {
            const rc = linux.write(self.fd, bytes.ptr + off, bytes.len - off);
            switch (linux.errno(rc)) {
                .SUCCESS => |e| {
                    _ = e;
                    if (rc == 0) return FsError.Io;
                    off += rc;
                },
                .INTR => continue,
                else => |e| return errnoToFs(e),
            }
        }
    }

    pub fn seekTo(self: Fd, offset: u64) FsError!void {
        // `std.os.linux.lseek` does not compile for 32-bit targets in 0.17.1
        // (the generic branch passes a u64 offset to a 3-argument syscall), so
        // 32-bit builds issue the syscall themselves. All offsets used here are
        // file sizes below 4 GiB.
        const rc = if (comptime @sizeOf(usize) == 8)
            linux.lseek(self.fd, @intCast(offset), 0)
        else blk: {
            if (offset > std.math.maxInt(u32)) break :blk @as(usize, @bitCast(@as(isize, -22))); // -EINVAL
            break :blk linux.syscall3(.lseek, @as(usize, @intCast(self.fd)), @as(usize, @intCast(offset)), 0);
        };
        switch (linux.errno(rc)) {
            .SUCCESS => return,
            else => |e| return errnoToFs(e),
        }
    }

    pub fn size(self: Fd) FsError!u64 {
        var st: linux.Statx = std.mem.zeroes(linux.Statx);
        const rc = linux.statx(self.fd, "", AT.EMPTY_PATH, STATX_BASIC, &st);
        switch (linux.errno(rc)) {
            .SUCCESS => return st.size,
            else => |e| return errnoToFs(e),
        }
    }

    pub fn sync(self: Fd) FsError!void {
        const rc = linux.fsync(self.fd);
        switch (linux.errno(rc)) {
            .SUCCESS => return,
            else => |e| return errnoToFs(e),
        }
    }

    pub fn setMode(self: Fd, mode: u32) void {
        _ = linux.fchmod(self.fd, mode);
    }

    pub fn setModeStrict(self: Fd, mode: u32) FsError!void {
        switch (linux.errno(linux.fchmod(self.fd, mode))) {
            .SUCCESS => {},
            else => |e| return errnoToFs(e),
        }
    }

    pub fn readToEndAlloc(self: Fd, alloc: Allocator, max: usize) ![]u8 {
        var out = std.array_list.Managed(u8).init(alloc);
        var buf: [64 * 1024]u8 = undefined;
        while (true) {
            const n = try self.read(&buf);
            if (n == 0) break;
            if (out.items.len + n > max) return FsError.Io;
            try out.appendSlice(buf[0..n]);
        }
        return out.toOwnedSlice();
    }
};

fn openAt(path: []const u8, flags: linux.O, mode: u32) FsError!Fd {
    var buf: [max_path]u8 = undefined;
    const z = try pathZ(path, &buf);
    const rc = linux.openat(AT.FDCWD, z, flags, mode);
    switch (linux.errno(rc)) {
        .SUCCESS => return .{ .fd = @intCast(rc) },
        else => |e| return errnoToFs(e),
    }
}

/// Open an existing regular file read-only with O_NOFOLLOW: the symlink
/// decision and the open are one kernel operation (no TOCTOU window).
pub fn openReadNoFollow(path: []const u8) FsError!Fd {
    const f = try openAt(path, .{ .ACCMODE = .RDONLY, .NOFOLLOW = true, .CLOEXEC = true }, 0);
    var st: linux.Statx = std.mem.zeroes(linux.Statx);
    const rc = linux.statx(f.fd, "", AT.EMPTY_PATH, STATX_TYPE_ONLY, &st);
    if (linux.errno(rc) != .SUCCESS) {
        f.close();
        return FsError.Io;
    }
    if (!linux.S.ISREG(st.mode)) {
        f.close();
        return FsError.NotRegular;
    }
    return f;
}

/// Open for append (create if absent) with O_NOFOLLOW.
pub fn openAppendNoFollow(path: []const u8, mode: u32) FsError!Fd {
    const f = try openAt(path, .{ .ACCMODE = .WRONLY, .APPEND = true, .CREAT = true, .NOFOLLOW = true, .CLOEXEC = true }, mode);
    var st: linux.Statx = std.mem.zeroes(linux.Statx);
    const rc = linux.statx(f.fd, "", AT.EMPTY_PATH, STATX_TYPE_ONLY, &st);
    if (linux.errno(rc) != .SUCCESS) {
        f.close();
        return FsError.Io;
    }
    if (!linux.S.ISREG(st.mode)) {
        f.close();
        return FsError.NotRegular;
    }
    return f;
}

/// Create or open an existing regular file for writing, never following a
/// symlink at the final component.
pub fn createNoFollow(path: []const u8, mode: u32, truncate: bool) FsError!Fd {
    return openAt(path, .{
        .ACCMODE = .RDWR,
        .CREAT = true,
        .NOFOLLOW = true,
        .CLOEXEC = true,
        .TRUNC = truncate,
    }, mode);
}

// --------------------------------------------------------------- metadata

pub fn isSymlink(path: []const u8) bool {
    const st = statx(path, STATX_NOFOLLOW) catch return false;
    return linux.S.ISLNK(st.mode);
}

pub fn isRegularNoFollow(path: []const u8) bool {
    const st = statx(path, STATX_NOFOLLOW) catch return false;
    return linux.S.ISREG(st.mode);
}

pub fn isDirNoFollow(path: []const u8) bool {
    const st = statx(path, STATX_NOFOLLOW) catch return false;
    return linux.S.ISDIR(st.mode);
}

pub fn isFileNoFollow(path: []const u8) bool {
    return isRegularNoFollow(path);
}

pub fn exists(path: []const u8) bool {
    return (statTry(path) catch return false) != null;
}

pub fn fileSize(path: []const u8) !u64 {
    const st = try statNoFollow(path);
    return st.size;
}

pub fn fsyncDir(path: []const u8) !void {
    const f = try openAt(path, .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true }, 0);
    defer f.close();
    try f.sync();
}

pub fn fsyncFile(path: []const u8) !void {
    const f = try openAt(path, .{ .ACCMODE = .RDONLY, .NOFOLLOW = true, .CLOEXEC = true }, 0);
    defer f.close();
    try f.sync();
}

pub fn unlink(path: []const u8) void {
    var buf: [max_path]u8 = undefined;
    const z = pathZ(path, &buf) catch return;
    _ = linux.unlinkat(AT.FDCWD, z, 0);
}

pub fn unlinkStrict(path: []const u8) !void {
    var buf: [max_path]u8 = undefined;
    const z = try pathZ(path, &buf);
    switch (linux.errno(linux.unlinkat(AT.FDCWD, z, 0))) {
        .SUCCESS, .NOENT => {},
        else => |e| return errnoToFs(e),
    }
}

pub fn rename(old: []const u8, new: []const u8) !void {
    var obuf: [max_path]u8 = undefined;
    var nbuf: [max_path]u8 = undefined;
    const oz = try pathZ(old, &obuf);
    const nz = try pathZ(new, &nbuf);
    switch (linux.errno(linux.renameat(AT.FDCWD, oz, AT.FDCWD, nz))) {
        .SUCCESS => return,
        else => |e| return errnoToFs(e),
    }
}

pub fn chmod(path: []const u8, mode: u32) void {
    var buf: [max_path]u8 = undefined;
    const z = pathZ(path, &buf) catch return;
    _ = linux.fchmodat(AT.FDCWD, z, mode);
}

// ---------------------------------------------------------------- content

pub fn readFileAlloc(alloc: Allocator, path: []const u8, max: usize) ![]u8 {
    const f = try openReadNoFollow(path);
    defer f.close();
    return f.readToEndAlloc(alloc, max);
}

pub fn readFileAllocStrict(alloc: Allocator, path: []const u8, max: usize) ![]u8 {
    return readFileAlloc(alloc, path, max);
}

/// Read the last `window` bytes of a regular file (audit tail probing).
pub fn readTailAlloc(alloc: Allocator, path: []const u8, window: u64) ![]u8 {
    const f = try openReadNoFollow(path);
    defer f.close();
    const size = try f.size();
    const want: u64 = @min(size, window);
    try f.seekTo(size - want);
    const buf = try alloc.alloc(u8, @intCast(want));
    errdefer alloc.free(buf);
    const n = try f.readAll(buf);
    return buf[0..n];
}

pub fn fileSha256(path: []const u8) ![64]u8 {
    return fileSha256NoFollow(path);
}

/// Hash from an already-open descriptor, so the bytes hashed are exactly the
/// bytes of the object that was fstat'ed (no path re-open, no rename/swap
/// between the type check and the digest).
pub fn fdSha256(f: Fd) ![64]u8 {
    try f.seekTo(0);
    var h = std.crypto.hash.sha2.Sha256.init(.{});
    var buf: [64 * 1024]u8 = undefined;
    while (true) {
        const n = try f.read(&buf);
        if (n == 0) break;
        h.update(buf[0..n]);
    }
    var out: [32]u8 = undefined;
    h.final(&out);
    return std.fmt.bytesToHex(out, .lower);
}

/// Hash a regular file opened with O_NOFOLLOW, so the digest belongs to the
/// file that was type-checked (no symlink swap in between).
pub fn fileSha256NoFollow(path: []const u8) ![64]u8 {
    const f = try openReadNoFollow(path);
    defer f.close();
    var h = std.crypto.hash.sha2.Sha256.init(.{});
    var buf: [64 * 1024]u8 = undefined;
    while (true) {
        const n = try f.read(&buf);
        if (n == 0) break;
        h.update(buf[0..n]);
    }
    var out: [32]u8 = undefined;
    h.final(&out);
    return std.fmt.bytesToHex(out, .lower);
}

/// Write `data` at `path` atomically: temp file in the same directory,
/// fsync the file, rename over the target, fsync the directory.
pub fn writeAtomic(path: []const u8, data: []const u8, mode: u32) !void {
    if (isSymlink(path)) return FsError.UnsafePath;
    const parent = dirname(path);
    try mkdirp(parent);
    var rand: [12]u8 = undefined;
    util.randomBytes(&rand);
    const token = std.fmt.bytesToHex(rand, .lower);
    const tmp = try std.fmt.allocPrint(std.heap.page_allocator, "{s}/.{s}.tmp.{s}", .{ parent, std.fs.path.basename(path), token });
    defer std.heap.page_allocator.free(tmp);
    const f = openAt(tmp, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .NOFOLLOW = true, .CLOEXEC = true }, mode) catch return FsError.Io;
    var closed = false;
    defer if (!closed) f.close();
    f.writeAll(data) catch {
        f.close();
        closed = true;
        unlink(tmp);
        return FsError.Io;
    };
    f.sync() catch {
        f.close();
        closed = true;
        unlink(tmp);
        return FsError.Io;
    };
    f.close();
    closed = true;
    chmod(tmp, mode);
    rename(tmp, path) catch {
        unlink(tmp);
        return FsError.Io;
    };
    try fsyncDir(parent);
}

pub fn writeJson(alloc: Allocator, path: []const u8, v: util.Value, mode: u32) !void {
    // The serialized bytes are transient: use the request arena when one is
    // installed (the caller's `alloc` is the long-lived process allocator, and
    // freeing into that would leak one body per write). Outside a request
    // `scratch()` is the process allocator, so the free below still balances.
    _ = alloc;
    const scratch = util.scratch();
    const body = try util.canonicalAlloc(scratch, v);
    defer scratch.free(body);
    const with_nl = try std.fmt.allocPrint(scratch, "{s}\n", .{body});
    defer scratch.free(with_nl);
    try writeAtomic(path, with_nl, mode);
}

pub fn readJson(alloc: Allocator, path: []const u8) !util.Parsed {
    const data = readFileAllocStrict(alloc, path, 64 * 1024 * 1024) catch |err| switch (err) {
        FsError.SymLinkLoop => return FsError.UnsafePath,
        else => return err,
    };
    // The file bytes are transient: `parse` copies every string it keeps, so
    // the read buffer must be released here. Leaving it behind leaked the whole
    // document on every read (the runtime-state file alone grew with the
    // pending map, which is exactly the unbounded RSS slope RX-06 was about).
    defer alloc.free(data);
    return util.parse(alloc, data) catch return util.Error.InvalidJson;
}

/// Same contract as `readJson`, kept for call sites that must make the strict
/// intent explicit: every filesystem failure reaches the caller.
pub fn readJsonStrict(alloc: Allocator, path: []const u8) !util.Parsed {
    return readJson(alloc, path);
}

pub fn copyFile(src: []const u8, dst: []const u8, mode: u32) !void {
    const data = readFileAlloc(std.heap.page_allocator, src, 256 * 1024 * 1024) catch return FsError.Io;
    defer std.heap.page_allocator.free(data);
    try writeAtomic(dst, data, mode);
}

// ------------------------------------------------------------- directory

pub const Dir = struct {
    fd: linux.fd_t,

    pub fn close(self: Dir) void {
        _ = linux.close(self.fd);
    }

    /// Iterate entry names. Unreadable directories return an error rather than
    /// an empty listing.
    pub fn listNames(self: Dir, alloc: Allocator) ![][]u8 {
        var out = std.array_list.Managed([]u8).init(alloc);
        var buf: [16 * 1024]u8 align(8) = undefined;
        while (true) {
            const rc = linux.getdents64(self.fd, &buf, buf.len);
            const n = switch (linux.errno(rc)) {
                .SUCCESS => rc,
                .INTR => continue,
                else => |e| return errnoToFs(e),
            };
            if (n == 0) break;
            var off: usize = 0;
            while (off < n) {
                const rec: *align(1) linux.dirent64 = @ptrCast(@alignCast(&buf[off]));
                const rec_len = rec.reclen;
                if (rec_len == 0 or off + rec_len > n) return FsError.Io;
                const name_off = @offsetOf(linux.dirent64, "name");
                const name_ptr: [*]u8 = @ptrCast(&buf[off + name_off]);
                var len: usize = 0;
                while (len < rec_len - name_off and name_ptr[len] != 0) len += 1;
                const name = name_ptr[0..len];
                if (!(name.len == 1 and name[0] == '.') and !(name.len == 2 and name[0] == '.' and name[1] == '.')) {
                    try out.append(try alloc.dupe(u8, name));
                }
                off += rec_len;
            }
        }
        return out.toOwnedSlice();
    }
};

pub fn openDirNoFollow(path: []const u8) !Dir {
    const f = try openAt(path, .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .NOFOLLOW = true, .CLOEXEC = true }, 0);
    return .{ .fd = f.fd };
}

/// Legacy lenient listing: a missing/unreadable directory reads as empty.
pub fn listNames(alloc: Allocator, path: []const u8) ![][]u8 {
    const dir = openDirNoFollow(path) catch return &[_][]u8{};
    defer dir.close();
    return dir.listNames(alloc) catch &[_][]u8{};
}

/// Directory listing that refuses to report an unreadable directory as empty.
pub fn listNamesStrict(alloc: Allocator, path: []const u8) ![][]u8 {
    const dir = try openDirNoFollow(path);
    defer dir.close();
    return dir.listNames(alloc);
}

/// Recursively delete a directory (test cleanup only). Bounded depth and no
/// recursion into a path we could not stat.
pub fn removeTree(path: []const u8) !void {
    try removeTreeDepth(path, 0);
}

fn removeTreeDepth(path: []const u8, depth: usize) !void {
    if (depth > 32) return FsError.Io;
    const dir = openDirNoFollow(path) catch |err| switch (err) {
        FsError.FileNotFound, FsError.NotDir => return,
        else => return err,
    };
    const names = dir.listNames(std.heap.smp_allocator) catch |err| {
        dir.close();
        return err;
    };
    dir.close();
    for (names) |name| {
        const child = std.fmt.allocPrint(std.heap.smp_allocator, "{s}/{s}", .{ path, name }) catch continue;
        defer std.heap.smp_allocator.free(child);
        const maybe_st = statTry(child) catch null;
        if (maybe_st) |st| {
            if (linux.S.ISDIR(st.mode)) {
                try removeTreeDepth(child, depth + 1);
            } else {
                unlink(child);
            }
        }
        std.heap.smp_allocator.free(name);
    }
    std.heap.smp_allocator.free(names);
    var buf: [max_path]u8 = undefined;
    const z = pathZ(path, &buf) catch return;
    _ = linux.unlinkat(AT.FDCWD, z, AT.REMOVEDIR);
}

// ------------------------------------------------------------------ lock

/// Exclusive advisory lock (flock LOCK_EX), matching Python's FileLock.
pub const FileLock = struct {
    fd: linux.fd_t,

    pub fn acquire(path: []const u8) !FileLock {
        try mkdirp(dirname(path));
        const f = try createNoFollow(path, 0o600, false);
        switch (linux.errno(linux.flock(f.fd, LOCK_EX))) {
            .SUCCESS => return .{ .fd = f.fd },
            else => {
                f.close();
                return FsError.Io;
            },
        }
    }

    /// Non-blocking exclusive lock; returns null when another process holds it.
    pub fn tryAcquire(path: []const u8) !?FileLock {
        try mkdirp(dirname(path));
        const f = try createNoFollow(path, 0o600, false);
        switch (linux.errno(linux.flock(f.fd, LOCK_EX | LOCK_NB))) {
            .SUCCESS => return .{ .fd = f.fd },
            else => {
                f.close();
                return null;
            },
        }
    }

    /// Shared advisory lock (flock LOCK_SH), matching Python's
    /// `_lifecycle_lock(shared=True)`: readers may overlap, a lifecycle
    /// mutation excludes them. Read-only, so an unprivileged reader can take it
    /// on a root-owned lock file it may read.
    pub fn acquireShared(path: []const u8) !FileLock {
        const f = try openReadNoFollow(path);
        switch (linux.errno(linux.flock(f.fd, LOCK_SH))) {
            .SUCCESS => return .{ .fd = f.fd },
            else => {
                f.close();
                return FsError.Io;
            },
        }
    }

    /// Non-blocking shared lock: returns null when a writer holds the lock.
    /// Callers that must not stall an IPC worker loop over this with a
    /// deadline instead of blocking indefinitely on a foreign holder.
    pub fn tryAcquireShared(path: []const u8) !?FileLock {
        const f = try openReadNoFollow(path);
        switch (linux.errno(linux.flock(f.fd, LOCK_SH | LOCK_NB))) {
            .SUCCESS => return .{ .fd = f.fd },
            .AGAIN => {
                f.close();
                return null;
            },
            else => {
                f.close();
                return FsError.Io;
            },
        }
    }

    pub fn release(self: *FileLock) void {
        _ = linux.flock(self.fd, LOCK_UN);
        _ = linux.close(self.fd);
    }
};
