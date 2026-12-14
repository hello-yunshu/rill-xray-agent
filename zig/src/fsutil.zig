//! Fail-closed filesystem helpers: fsync'd atomic writes, symlink rejection,
//! flock-based single-writer locks and JSON read/write with the exact byte
//! layout of the Python reference (canonical JSON + trailing newline).
const std = @import("std");
const util = @import("util.zig");

pub const Allocator = std.mem.Allocator;
pub const FsError = error{
    UnsafePath,
    SymlinkRejected,
    NotRegular,
    Io,
};

pub fn mkdirp(path: []const u8) !void {
    try std.fs.cwd().makePath(path);
}

pub fn dirname(path: []const u8) []const u8 {
    return std.fs.path.dirname(path) orelse ".";
}

pub fn join(alloc: Allocator, parts: []const []const u8) ![]u8 {
    return std.fs.path.join(alloc, parts);
}

pub fn exists(path: []const u8) bool {
    _ = std.fs.cwd().access(path, .{}) catch return false;
    return true;
}

pub fn isSymlink(path: []const u8) bool {
    const st = std.posix.fstatat(std.posix.AT.FDCWD, path, std.posix.AT.SYMLINK_NOFOLLOW) catch return false;
    return std.posix.S.ISLNK(st.mode);
}

pub fn isRegularNoFollow(path: []const u8) bool {
    const st = std.posix.fstatat(std.posix.AT.FDCWD, path, std.posix.AT.SYMLINK_NOFOLLOW) catch return false;
    return std.posix.S.ISREG(st.mode);
}

pub fn isDirNoFollow(path: []const u8) bool {
    const st = std.posix.fstatat(std.posix.AT.FDCWD, path, std.posix.AT.SYMLINK_NOFOLLOW) catch return false;
    return std.posix.S.ISDIR(st.mode);
}

pub fn isFileNoFollow(path: []const u8) bool {
    const st = std.posix.fstatat(std.posix.AT.FDCWD, path, std.posix.AT.SYMLINK_NOFOLLOW) catch return false;
    return std.posix.S.ISREG(st.mode);
}

pub const Stat = struct {
    size: u64,
    mode: u32,
    uid: u32,
    nlink: u64,
};

pub fn statNoFollow(path: []const u8) !Stat {
    const st = std.posix.fstatat(std.posix.AT.FDCWD, path, std.posix.AT.SYMLINK_NOFOLLOW) catch return FsError.Io;
    return .{
        .size = @intCast(st.size),
        .mode = st.mode,
        .uid = st.uid,
        .nlink = @intCast(st.nlink),
    };
}

pub fn fsyncDir(path: []const u8) !void {
    // openDir() may use O_PATH on Linux, where fsync returns EBADF; open a
    // real read-only directory descriptor instead.
    const fd = std.posix.open(path, .{ .DIRECTORY = true, .CLOEXEC = true }, 0) catch return FsError.Io;
    defer std.posix.close(fd);
    std.posix.fsync(fd) catch return FsError.Io;
}

pub fn fsyncFile(path: []const u8) !void {
    var f = std.fs.cwd().openFile(path, .{ .mode = .read_only }) catch return FsError.Io;
    defer f.close();
    std.posix.fsync(f.handle) catch return FsError.Io;
}

pub fn readFileAlloc(alloc: Allocator, path: []const u8, max: usize) ![]u8 {
    var f = std.fs.cwd().openFile(path, .{ .mode = .read_only }) catch return FsError.Io;
    defer f.close();
    return f.readToEndAlloc(alloc, max) catch return FsError.Io;
}

pub fn unlink(path: []const u8) void {
    std.fs.cwd().deleteFile(path) catch {};
}

pub fn rename(old: []const u8, new: []const u8) !void {
    std.fs.cwd().rename(old, new) catch return FsError.Io;
}

pub fn chmod(path: []const u8, mode: u32) void {
    const st = std.posix.fstatat(std.posix.AT.FDCWD, path, std.posix.AT.SYMLINK_NOFOLLOW) catch return;
    _ = st;
    std.posix.fchmodat(std.posix.AT.FDCWD, path, @intCast(mode), 0) catch {};
}

/// Write `data` at `path` atomically: temp file in the same directory,
/// fsync the file, rename over the target, fsync the directory.
/// A symlink at the target is rejected before anything is written.
pub fn writeAtomic(path: []const u8, data: []const u8, mode: u32) !void {
    if (isSymlink(path)) return FsError.UnsafePath;
    const parent = dirname(path);
    try mkdirp(parent);
    var rand: [12]u8 = undefined;
    std.crypto.random.bytes(&rand);
    const token = std.fmt.bytesToHex(rand, .lower);
    const tmp = try std.fmt.allocPrint(std.heap.page_allocator, "{s}/.{s}.tmp.{s}", .{ parent, std.fs.path.basename(path), token });
    defer std.heap.page_allocator.free(tmp);
    var f = std.fs.cwd().createFile(tmp, .{ .exclusive = true, .mode = mode }) catch return FsError.Io;
    var closed = false;
    defer if (!closed) f.close();
    f.writeAll(data) catch {
        f.close();
        closed = true;
        unlink(tmp);
        return FsError.Io;
    };
    std.posix.fsync(f.handle) catch {
        f.close();
        closed = true;
        unlink(tmp);
        return FsError.Io;
    };
    f.close();
    closed = true;
    chmod(tmp, mode);
    std.fs.cwd().rename(tmp, path) catch {
        unlink(tmp);
        return FsError.Io;
    };
    try fsyncDir(parent);
}

pub fn writeJson(alloc: Allocator, path: []const u8, v: util.Value, mode: u32) !void {
    const body = try util.canonicalAlloc(alloc, v);
    defer alloc.free(body);
    const with_nl = try std.fmt.allocPrint(alloc, "{s}\n", .{body});
    defer alloc.free(with_nl);
    try writeAtomic(path, with_nl, mode);
}

pub fn readJson(alloc: Allocator, path: []const u8) !util.Parsed {
    if (isSymlink(path)) return FsError.UnsafePath;
    if (!isRegularNoFollow(path)) return FsError.NotRegular;
    const data = try readFileAlloc(alloc, path, 64 * 1024 * 1024);
    return util.parse(alloc, data) catch return util.Error.InvalidJson;
}

pub fn fileSha256(path: []const u8) ![64]u8 {
    var f = std.fs.cwd().openFile(path, .{ .mode = .read_only }) catch return FsError.Io;
    defer f.close();
    var h = std.crypto.hash.sha2.Sha256.init(.{});
    var buf: [64 * 1024]u8 = undefined;
    while (true) {
        const n = f.read(&buf) catch return FsError.Io;
        if (n == 0) break;
        h.update(buf[0..n]);
    }
    var out: [32]u8 = undefined;
    h.final(&out);
    return std.fmt.bytesToHex(out, .lower);
}

pub fn listNames(alloc: Allocator, path: []const u8) ![][:0]u8 {
    var out = std.ArrayList([:0]u8).init(alloc);
    var dir = std.fs.cwd().openDir(path, .{ .iterate = true }) catch return out.toOwnedSlice();
    defer dir.close();
    var it = dir.iterate();
    while (it.next() catch null) |entry| {
        try out.append(try alloc.dupeZ(u8, entry.name));
    }
    return out.toOwnedSlice();
}

pub fn copyFile(src: []const u8, dst: []const u8, mode: u32) !void {
    const data = readFileAlloc(std.heap.page_allocator, src, 256 * 1024 * 1024) catch return FsError.Io;
    defer std.heap.page_allocator.free(data);
    try writeAtomic(dst, data, mode);
}

/// Exclusive advisory lock (flock LOCK_EX), matching Python's FileLock.
pub const FileLock = struct {
    file: std.fs.File,

    pub fn acquire(path: []const u8) !FileLock {
        try mkdirp(dirname(path));
        const f = std.fs.cwd().createFile(path, .{
            .read = true,
            .truncate = false,
            .mode = 0o600,
        }) catch return FsError.Io;
        std.posix.flock(f.handle, std.posix.LOCK.EX) catch {
            f.close();
            return FsError.Io;
        };
        return .{ .file = f };
    }

    /// Non-blocking exclusive lock; returns null when another process holds it.
    pub fn tryAcquire(path: []const u8) !?FileLock {
        try mkdirp(dirname(path));
        const f = std.fs.cwd().createFile(path, .{
            .read = true,
            .truncate = false,
            .mode = 0o600,
        }) catch return FsError.Io;
        std.posix.flock(f.handle, std.posix.LOCK.EX | std.posix.LOCK.NB) catch {
            f.close();
            return null;
        };
        return FileLock{ .file = f };
    }

    pub fn release(self: *FileLock) void {
        std.posix.flock(self.file.handle, std.posix.LOCK.UN) catch {};
        self.file.close();
    }
};

pub fn fileSize(path: []const u8) !u64 {
    const st = try statNoFollow(path);
    return st.size;
}
