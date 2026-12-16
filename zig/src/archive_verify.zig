//! Pre-execution verification for canonical tar.gz bundles.
//!
//! The bootstrap must not need Python and must not extract first and validate
//! later. This module verifies the complete gzip stream and every tar header,
//! enforces the exact production member allowlist and bounded output, and only
//! then allows extraction. Extraction is performed by the trusted system tar
//! into a private temporary directory; no path from the archive reaches a shell
//! command line.
const std = @import("std");
const util = @import("util.zig");
const fs = @import("fsutil.zig");

pub const MAX_BUNDLE_BYTES: u64 = 256 * 1024 * 1024;
pub const MAX_MEMBERS: usize = 4096;
pub const MAX_MEMBER_BYTES: u64 = 64 * 1024 * 1024;
pub const MAX_TOTAL_BYTES: u64 = 768 * 1024 * 1024;
pub const TRIPLES = [_][]const u8{ "x86_64-linux-musl", "aarch64-linux-musl", "arm-linux-musleabihf" };
pub const ENTRYPOINTS = [_][]const u8{
    "rill-xray-agent",               "rill-xray-agent-agent",       "rill-xray-agent-apply",
    "rill-xray-agent-auto-evaluate", "rill-xray-agent-root-policy", "rill-xray-agent-runtime",
    "rill-xray-agent-observer",      "rill-xray-agent-manage",      "rill-xray-agent-rillml",
    "rill-xray-agent-install",
};
const TOP_TOPS = [_][]const u8{ "rill_payload", "scripts", "systemd" };

pub const VerifyError = error{
    UnexpectedMember,
    UnsafePath,
    DuplicateMember,
    NonRegularMember,
    TooManyMembers,
    MemberTooLarge,
    TotalTooLarge,
    MissingInstaller,
    MissingValidator,
    InvalidArchive,
    OutOfMemory,
};

pub fn safeMemberName(name: []const u8) bool {
    if (name.len == 0 or name[0] == '/' or std.mem.indexOfScalar(u8, name, 0) != null) return false;
    if (std.mem.indexOf(u8, name, "\\") != null) return false;
    var it = std.mem.splitScalar(u8, name, '/');
    while (it.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return false;
    }
    return true;
}

fn allowedMember(name: []const u8) bool {
    if (!safeMemberName(name)) return false;
    for (TOP_TOPS) |top| {
        if (std.mem.startsWith(u8, name, top) and name.len > top.len and name[top.len] == '/') return true;
    }
    var it = std.mem.splitScalar(u8, name, '/');
    if (!std.mem.eql(u8, it.next() orelse return false, "assets")) return false;
    if (!std.mem.eql(u8, it.next() orelse return false, "zig")) return false;
    const triple = it.next() orelse return false;
    if (!in(&TRIPLES, triple)) return false;
    const rest = it.rest();
    if (std.mem.eql(u8, rest, "manifest.json") or std.mem.eql(u8, rest, "SHA256SUMS")) return true;
    var bit = std.mem.splitScalar(u8, rest, '/');
    if (!std.mem.eql(u8, bit.next() orelse return false, "bin")) return false;
    return in(&ENTRYPOINTS, bit.rest());
}

fn in(list: []const []const u8, value: []const u8) bool {
    for (list) |x| if (std.mem.eql(u8, x, value)) return true;
    return false;
}

const Header = extern struct {
    name: [100]u8,
    mode: [8]u8,
    uid: [8]u8,
    gid: [8]u8,
    size: [12]u8,
    mtime: [12]u8,
    checksum: [8]u8,
    typeflag: u8,
    linkname: [100]u8,
    magic: [6]u8,
    version: [2]u8,
    uname: [32]u8,
    gname: [32]u8,
    devmajor: [8]u8,
    devminor: [8]u8,
    prefix: [155]u8,
    padding: [12]u8,
};

fn octal(field: []const u8) ?u64 {
    var value: u64 = 0;
    var digits: usize = 0;
    for (field) |c| {
        if (c == 0 or c == ' ') continue;
        if (c < '0' or c > '7') return null;
        value = value * 8 + (c - '0');
        if (value > MAX_TOTAL_BYTES) return null;
        digits += 1;
    }
    return if (digits == 0) 0 else value;
}

fn cString(field: []const u8) []const u8 {
    return std.mem.sliceTo(field, 0);
}

/// Verify an uncompressed tar stream that has already been size-bounded.
/// GNU/PAX extension headers are rejected rather than interpreted, preventing
/// an extension from hiding or rewriting the effective member name.
pub fn verifyTar(alloc: std.mem.Allocator, tar_bytes: []const u8) !void {
    var seen = std.StringHashMap(void).init(alloc);
    defer seen.deinit();
    var offset: usize = 0;
    var total: u64 = 0;
    var count: usize = 0;
    var installer = false;
    while (offset + 512 <= tar_bytes.len) {
        const header: *const Header = @ptrCast(@alignCast(tar_bytes.ptr + offset));
        offset += 512;
        if (header.name[0] == 0) break;
        const size = octal(&header.size) orelse return error.InvalidArchive;
        if (size > MAX_MEMBER_BYTES) return error.MemberTooLarge;
        total += size;
        if (total > MAX_TOTAL_BYTES) return error.TotalTooLarge;
        const typeflag = header.typeflag;
        if (typeflag != '0' and typeflag != 0) return error.NonRegularMember;
        var name = cString(&header.name);
        if (name.len == 0) return error.InvalidArchive;
        if (!std.mem.eql(u8, cString(&header.prefix), "")) {
            var combined: [256]u8 = undefined;
            const prefix = cString(&header.prefix);
            if (prefix.len + 1 + name.len >= combined.len) return error.UnsafePath;
            @memcpy(combined[0..prefix.len], prefix);
            combined[prefix.len] = '/';
            @memcpy(combined[prefix.len + 1 .. prefix.len + 1 + name.len], name);
            name = combined[0 .. prefix.len + 1 + name.len];
        }
        if (!allowedMember(name)) return error.UnexpectedMember;
        if (seen.contains(name)) return error.DuplicateMember;
        try seen.put(try alloc.dupe(u8, name), {});
        count += 1;
        if (count > MAX_MEMBERS) return error.TooManyMembers;
        if (std.mem.eql(u8, name, "scripts/rill_xray_agent_install.sh")) installer = true;
        const padded = (size + 511) & ~@as(u64, 511);
        if (padded > tar_bytes.len - offset) return error.InvalidArchive;
        offset += @intCast(padded);
    }
    if (!installer) return error.MissingInstaller;
    if (!seen.contains("scripts/native_payload_check.py") and
        !seen.contains("bin/rill-xray-agent-verify")) return error.MissingValidator;
}

/// Verify gzip bytes and return the decompressed tar in an arena-owned buffer.
/// Callers keep the arena alive through extraction.
pub fn verifyGzip(alloc: std.mem.Allocator, compressed: []const u8) ![]u8 {
    var input: std.Io.Reader = .fixed(compressed);
    var window: [std.compress.flate.max_window_len]u8 = undefined;
    var decompressor = std.compress.flate.Decompress.init(&input, .gzip, &window);
    const plain = decompressor.reader.allocRemaining(alloc, .limited(MAX_TOTAL_BYTES)) catch return error.InvalidArchive;
    if (plain.len == 0 or plain.len > MAX_TOTAL_BYTES) return error.TotalTooLarge;
    try verifyTar(alloc, plain);
    return plain;
}
