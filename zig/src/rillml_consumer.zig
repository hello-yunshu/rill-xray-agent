//! Native RillML prebuilt-asset consumer (FZ-04).
//!
//! This is a read-only consumer of signed upstream release metadata. It does
//! not build RillML, update pins, or trust a key carried by an index. The
//! production trust root and expected release are frozen below; fixture roots
//! and crash hooks are compiled only into the explicit black-box test binary.
const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;
const util = @import("util.zig");
const fs = @import("fsutil.zig");
const build_options = @import("build_options");

pub const Allocator = std.mem.Allocator;
pub const Value = util.Value;
pub const Ed25519 = std.crypto.sign.Ed25519;

pub const STABLE_INDEX_URL = "https://github.com/hello-yunshu/rill-ml/releases/download/v1.5.3/stable-index.json";
pub const DEFAULT_PUBLISHER_KEY_ID = "rillml-examples-2026-001";
pub const DEFAULT_PUBLIC_KEY_HEX = "29fd1fc2f22bd7e405aec167ff0a0d8de791f011c415075d4c5f9f64fd93fc2e";
// Rotation overlap (mirrors latest main's Python consumer): the old key stays
// trusted for historical immutable indexes such as the pinned v1.5.3 release,
// while new indexes are published under the 002 key. Every publisherKeyId is
// bound to exactly one public key; an id outside this table is never trusted.
pub const ROTATED_PUBLISHER_KEY_ID = "rillml-examples-2026-002";
pub const ROTATED_PUBLIC_KEY_HEX = "20ca447b4659b7f7fd8ae1eb3f74f4f6320c51b6c192857d6c54d921186eaf31";
pub const EXPECTED_RELEASE_VERSION = "1.5.3";
pub const SUPPORTED_API_VERSION: i64 = 2;

pub const MAX_INDEX_BYTES: usize = 512 * 1024;
pub const MAX_ARTIFACT_BYTES: u64 = 128 * 1024 * 1024;
pub const MAX_SAFE_INTEGER: u64 = (1 << 53) - 1;
pub const MAX_IPC_LINE_BYTES: usize = 1024 * 1024;
pub const MAX_PROCESS_OUTPUT: usize = 1024 * 1024;
pub const DEFAULT_TIMEOUT_MS: u64 = 60_000;
pub const PROBE_TIMEOUT_MS: u64 = 30_000;
pub const DOWNLOAD_ATTEMPTS: u32 = 4;
pub const MAX_REDIRECTS: usize = 5;
pub const RUNTIME_NAME = "rill-runtime";

/// One publisher identity bound to exactly one Ed25519 public key. The table
/// is the whole production trust root: index publishers outside it are
/// rejected before any signature is even considered.
pub const PublisherKey = struct {
    id: []const u8,
    public_key_hex: []const u8,
};

pub const DEFAULT_PUBLISHER_KEYS = [_]PublisherKey{
    .{ .id = DEFAULT_PUBLISHER_KEY_ID, .public_key_hex = DEFAULT_PUBLIC_KEY_HEX },
    .{ .id = ROTATED_PUBLISHER_KEY_ID, .public_key_hex = ROTATED_PUBLIC_KEY_HEX },
};

/// Resolve a signed `publisherKeyId` to its pinned public key. Unknown ids
/// return null so callers fail closed instead of enumerating keys.
pub fn trustedPublisherKey(key_id: []const u8) ?[]const u8 {
    for (DEFAULT_PUBLISHER_KEYS) |entry| {
        if (std.mem.eql(u8, entry.id, key_id)) return entry.public_key_hex;
    }
    return null;
}

pub const Error = error{
    RootRequired,
    BadUsage,
    UnsupportedPlatform,
    ValidationFailed,
    DownloadFailed,
    ProbeFailed,
    DowngradeRefused,
    NoRollback,
    RecoveryRequired,
    UnsafePath,
    LockBusy,
    StateInvalid,
} || std.mem.Allocator.Error || fs.FsError || util.Error;

pub fn errorCode(err: anyerror) []const u8 {
    // Python's CLI exposes rootRequired specially; every manager exception
    // historically uses rillmlError. Keep that stable code and put the more
    // precise native category in `reason` via errorReason().
    return if (err == error.RootRequired) "rootRequired" else "rillmlError";
}

pub fn errorReason(err: anyerror) []const u8 {
    return switch (err) {
        error.RootRequired => "rootRequired",
        error.BadUsage => "rillmlUsage",
        error.UnsupportedPlatform => "rillmlUnsupported",
        error.ValidationFailed, error.InvalidJson, error.NonCanonicalNumber => "rillmlValidation",
        error.DownloadFailed => "rillmlDownload",
        error.ProbeFailed => "rillmlProbe",
        error.DowngradeRefused => "rillmlDowngradeRefused",
        error.NoRollback => "rillmlNoRollback",
        error.RecoveryRequired => "rillmlRecoveryRequired",
        error.UnsafePath, error.SymlinkRejected, error.SymLinkLoop => "rillmlUnsafePath",
        error.LockBusy => "rillmlLockBusy",
        error.StateInvalid => "rillmlStateInvalid",
        else => "rillmlError",
    };
}

pub fn errorMessage(err: anyerror) []const u8 {
    return switch (err) {
        error.RootRequired => "rillml lifecycle operations require root",
        error.BadUsage => "unsupported rillml command or arguments",
        error.UnsupportedPlatform => "unsupported or unidentified host platform",
        error.ValidationFailed => "rillml artifact or release-index validation failed",
        error.DownloadFailed => "rillml controlled download failed",
        error.ProbeFailed => "rillml runtime probe failed",
        error.DowngradeRefused => "refusing downgrade without explicit allow-downgrade",
        error.NoRollback => "no previous-good runtime available to restore",
        error.RecoveryRequired => "rillml transaction recovery required",
        error.UnsafePath => "unsafe rillml managed path",
        error.LockBusy => "rillml lifecycle lock unavailable",
        error.StateInvalid => "rillml state is invalid; refusing to overwrite or downgrade",
        error.OutOfMemory => "out of memory",
        else => "rillml operation failed",
    };
}

const Semver = struct { major: u64, minor: u64, patch: u64 };

fn parseSemver(text: []const u8) Error!Semver {
    if (text.len == 0 or text.len > 40) return error.ValidationFailed;
    var parts: [3][]const u8 = undefined;
    var count: usize = 0;
    var it = std.mem.splitScalar(u8, text, '.');
    while (it.next()) |part| {
        if (count == 3 or part.len == 0) return error.ValidationFailed;
        if (part.len > 1 and part[0] == '0') return error.ValidationFailed;
        for (part) |c| if (c < '0' or c > '9') return error.ValidationFailed;
        parts[count] = part;
        count += 1;
    }
    if (count != 3) return error.ValidationFailed;
    const a = std.fmt.parseInt(u64, parts[0], 10) catch return error.ValidationFailed;
    const b = std.fmt.parseInt(u64, parts[1], 10) catch return error.ValidationFailed;
    const c = std.fmt.parseInt(u64, parts[2], 10) catch return error.ValidationFailed;
    if (a > MAX_SAFE_INTEGER or b > MAX_SAFE_INTEGER or c > MAX_SAFE_INTEGER)
        return error.ValidationFailed;
    return .{ .major = a, .minor = b, .patch = c };
}

fn compareSemver(a: []const u8, b: []const u8) Error!std.math.Order {
    const x = try parseSemver(a);
    const y = try parseSemver(b);
    if (x.major != y.major) return std.math.order(x.major, y.major);
    if (x.minor != y.minor) return std.math.order(x.minor, y.minor);
    return std.math.order(x.patch, y.patch);
}

fn isSha256(text: []const u8) bool {
    if (text.len != 64) return false;
    for (text) |c| if (!((c >= '0' and c <= '9') or (c >= 'a' and c <= 'f'))) return false;
    return true;
}

fn isId(text: []const u8) bool {
    if (text.len == 0 or text.len > 128) return false;
    for (text) |c| {
        if (!((c >= 'A' and c <= 'Z') or (c >= 'a' and c <= 'z') or
            (c >= '0' and c <= '9') or c == '.' or c == '_' or c == '-')) return false;
    }
    return true;
}

fn decodeHex(comptime N: usize, text: []const u8) ![N]u8 {
    if (text.len != N * 2) return error.ValidationFailed;
    var out: [N]u8 = undefined;
    for (0..N) |i| {
        const hi = std.fmt.charToDigit(text[i * 2], 16) catch return error.ValidationFailed;
        const lo = std.fmt.charToDigit(text[i * 2 + 1], 16) catch return error.ValidationFailed;
        out[i] = (hi << 4) | lo;
    }
    return out;
}

const Url = struct {
    raw: []const u8,
    host: []const u8,
    origin_end: usize,
};

fn asciiLowerEqual(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| if (std.ascii.toLower(x) != std.ascii.toLower(y)) return false;
    return true;
}

fn validateHttpsUrl(raw: []const u8, allow_localhost: bool) Error!Url {
    return validateHttpsUrlKind(raw, allow_localhost, false);
}

fn validateArtifactUrl(raw: []const u8) Error!Url {
    return validateHttpsUrlKind(raw, testHooks().allow_localhost, true);
}

fn validateHttpsUrlKind(raw: []const u8, allow_localhost: bool, artifact: bool) Error!Url {
    if (raw.len == 0 or raw.len > 8192) return error.ValidationFailed;
    for (raw) |c| {
        if (c < 0x21 or c == 0x7f or c == '\\') return error.ValidationFailed;
    }
    const scheme_end = std.mem.indexOf(u8, raw, "://") orelse return error.ValidationFailed;
    if (!asciiLowerEqual(raw[0..scheme_end], "https")) return error.ValidationFailed;
    const authority_start = scheme_end + 3;
    const rest = raw[authority_start..];
    if (rest.len == 0) return error.ValidationFailed;
    const path_pos = std.mem.indexOfScalar(u8, rest, '/') orelse rest.len;
    const query_pos = std.mem.indexOfScalar(u8, rest, '?') orelse rest.len;
    const fragment_pos = std.mem.indexOfScalar(u8, rest, '#') orelse rest.len;
    if (fragment_pos < rest.len) return error.ValidationFailed;
    const authority_len = @min(path_pos, query_pos);
    if (authority_len == 0 or authority_len > 512) return error.ValidationFailed;
    const authority = rest[0..authority_len];
    if (std.mem.indexOfScalar(u8, authority, '@') != null) return error.ValidationFailed;
    var host = authority;
    if (host[0] == '[') {
        const close = std.mem.indexOfScalar(u8, host, ']') orelse return error.ValidationFailed;
        if (close == 1) return error.ValidationFailed;
        host = host[1..close];
        if (close + 1 != authority.len and authority[close + 1] != ':') return error.ValidationFailed;
    } else if (std.mem.lastIndexOfScalar(u8, host, ':')) |colon| {
        if (std.mem.indexOfScalar(u8, host, ':') == colon) {
            if (colon == 0) return error.ValidationFailed;
            const port = host[colon + 1 ..];
            if (port.len == 0) return error.ValidationFailed;
            _ = std.fmt.parseInt(u16, port, 10) catch return error.ValidationFailed;
            host = host[0..colon];
        }
    }
    if (host.len == 0) return error.ValidationFailed;
    for (host) |c| {
        if (!(std.ascii.isAlphanumeric(c) or c == '.' or c == '-' or c == ':'))
            return error.ValidationFailed;
    }
    // Loopback is a test-only transport convenience, never permission for a
    // signed production index to point management traffic at localhost.
    const localhost_allowed = if (artifact)
        (build_options.rillml_test_hooks and testHooks().allow_artifact_localhost)
    else
        (build_options.rillml_test_hooks and testHooks().allow_localhost and allow_localhost);
    if (!localhost_allowed) {
        var lower: [256]u8 = undefined;
        if (host.len >= lower.len) return error.ValidationFailed;
        for (host, 0..) |c, i| lower[i] = std.ascii.toLower(c);
        const h = lower[0..host.len];
        if (std.mem.eql(u8, h, "localhost") or std.mem.eql(u8, h, "127.0.0.1") or
            std.mem.eql(u8, h, "::1") or std.mem.eql(u8, h, "0.0.0.0"))
            return error.ValidationFailed;
    }
    return .{ .raw = raw, .host = host, .origin_end = authority_start + authority_len };
}

fn resolveRedirect(alloc: Allocator, base: []const u8, location: []const u8) ![]u8 {
    if (location.len == 0) return error.ValidationFailed;
    if (std.mem.startsWith(u8, location, "https://") or std.mem.startsWith(u8, location, "HTTPS://"))
        return alloc.dupe(u8, location);
    if (std.mem.startsWith(u8, location, "//"))
        return std.fmt.allocPrint(alloc, "https:{s}", .{location});
    const parsed = try validateHttpsUrl(base, testHooks().allow_localhost);
    if (location[0] == '/') {
        return std.fmt.allocPrint(alloc, "{s}{s}", .{ base[0..parsed.origin_end], location });
    }
    const base_path = std.mem.indexOfScalarPos(u8, base, parsed.origin_end, '/');
    if (std.mem.startsWith(u8, location, "?")) {
        const path_end = std.mem.indexOfAnyPos(u8, base, parsed.origin_end, "?#") orelse base.len;
        return std.fmt.allocPrint(alloc, "{s}{s}", .{ base[0..path_end], location });
    }
    const slash = if (base_path) |p| std.mem.lastIndexOfScalar(u8, base[0..p], '/') else null;
    const prefix_end = slash orelse parsed.origin_end;
    return std.fmt.allocPrint(alloc, "{s}/{s}", .{ base[0..prefix_end], location });
}

const TestHooks = struct {
    enabled: bool = false,
    allow_nonroot: bool = false,
    allow_localhost: bool = false,
    allow_artifact_localhost: bool = false,
    /// True only when a fixture explicitly supplies id+key. Production builds
    /// never set it, so the trust root always resolves from the pinned table.
    trust_override: bool = false,
    trusted_key_id: []const u8 = DEFAULT_PUBLISHER_KEY_ID,
    public_key_hex: []const u8 = DEFAULT_PUBLIC_KEY_HEX,
    expected_release: []const u8 = EXPECTED_RELEASE_VERSION,
    index_url: []const u8 = STABLE_INDEX_URL,
    platform: ?[]const u8 = null,
    curl: []const u8 = "/usr/bin/curl",
    curl_ca: ?[]const u8 = null,
    download_timeout_ms: u64 = DEFAULT_TIMEOUT_MS,
    probe_timeout_ms: u64 = PROBE_TIMEOUT_MS,
    crash_point: ?[]const u8 = null,
};

fn testHooks() TestHooks {
    if (!build_options.rillml_test_hooks) return .{};
    var h = TestHooks{ .enabled = true };
    // All overrides below are unreachable in production builds. The explicit
    // early return also makes it impossible for ambient CI variables to move
    // the production trust root, index URL, platform or crash behavior.
    if (util.getenv("RILLML_TEST_ALLOW_NONROOT")) |v| h.allow_nonroot = std.mem.eql(u8, v, "1");
    if (util.getenv("RILLML_TEST_ALLOW_LOCALHOST")) |v| h.allow_localhost = std.mem.eql(u8, v, "1");
    if (util.getenv("RILLML_TEST_ALLOW_ARTIFACT_LOCALHOST")) |v| h.allow_artifact_localhost = std.mem.eql(u8, v, "1");
    if (util.getenv("RILLML_TEST_KEY_ID")) |v| {
        h.trusted_key_id = v;
        h.trust_override = true;
    }
    if (util.getenv("RILLML_TEST_PUBLIC_KEY")) |v| {
        h.public_key_hex = v;
        h.trust_override = true;
    }
    if (util.getenv("RILLML_TEST_EXPECTED_RELEASE")) |v| h.expected_release = v;
    if (util.getenv("RILLML_TEST_INDEX_URL")) |v| h.index_url = v;
    h.platform = util.getenv("RILLML_TEST_PLATFORM");
    if (util.getenv("RILLML_TEST_CURL")) |v| h.curl = v;
    h.curl_ca = util.getenv("RILLML_TEST_CURL_CA");
    if (util.getenv("RILLML_TEST_PROBE_TIMEOUT_MS")) |v| {
        h.probe_timeout_ms = std.fmt.parseInt(u64, v, 10) catch PROBE_TIMEOUT_MS;
    }
    if (util.getenv("RILLML_TEST_DOWNLOAD_TIMEOUT_MS")) |v| {
        h.download_timeout_ms = std.fmt.parseInt(u64, v, 10) catch DEFAULT_TIMEOUT_MS;
    }
    h.crash_point = util.getenv("RILLML_TEST_CRASH");
    return h;
}

fn crashAt(point: []const u8) void {
    if (!build_options.rillml_test_hooks) return;
    const h = testHooks();
    if (h.crash_point) |wanted| {
        if (std.mem.eql(u8, wanted, point)) {
            _ = linux.kill(linux.getpid(), .KILL);
            linux.exit(97);
        }
    }
}

// ---------------------------------------------------------------- platform

pub const Platform = struct {
    os: []const u8,
    arch: []const u8,
    libc: ?[]const u8,
};

fn machineArch(machine: []const u8) ?[]const u8 {
    if (eqlAny(machine, &.{ "x86_64", "amd64", "x64" })) return "x86_64";
    if (eqlAny(machine, &.{ "aarch64", "arm64" })) return "aarch64";
    if (eqlAny(machine, &.{ "riscv64", "riscv64gc" })) return "riscv64";
    if (eqlAny(machine, &.{ "armv7", "armv7l", "armhf" })) return "armv7";
    if (std.mem.eql(u8, machine, "s390x")) return "s390x";
    if (eqlAny(machine, &.{ "powerpc64le", "ppc64le" })) return "powerpc64le";
    if (eqlAny(machine, &.{ "loongarch64", "loong64" })) return "loongarch64";
    return null;
}

fn eqlAny(value: []const u8, choices: []const []const u8) bool {
    for (choices) |c| if (std.mem.eql(u8, value, c)) return true;
    return false;
}

fn fileExists(path: []const u8) bool {
    return fs.exists(path);
}

fn detectLinuxLibc() ?[]const u8 {
    // The Agent is static musl: build ABI is not host evidence. Prefer the
    // same loader/Alpine evidence order as the Python consumer.
    if (fileExists("/etc/alpine-release")) return "musl";
    if (fileExists("/lib/ld-musl-x86_64.so.1") or
        fileExists("/lib/ld-musl-aarch64.so.1") or
        fileExists("/lib/ld-musl-armhf.so.1")) return "musl";
    if (fileExists("/lib64/ld-linux-x86-64.so.2") or
        fileExists("/lib/x86_64-linux-gnu/ld-linux-x86-64.so.2") or
        fileExists("/lib/x86_64-linux-gnu/libc.so.6") or
        fileExists("/lib/aarch64-linux-gnu/libc.so.6") or
        fileExists("/lib/arm-linux-gnueabihf/libc.so.6") or
        fileExists("/lib/aarch64-linux-gnu/ld-linux-aarch64.so.1")) return "gnu";
    return null;
}

pub fn detectPlatform() Error!Platform {
    if (build_options.rillml_test_hooks) {
        if (testHooks().platform) |spec| {
            var it = std.mem.splitScalar(u8, spec, '/');
            const os_name = it.next() orelse return error.UnsupportedPlatform;
            const arch_name = it.next() orelse return error.UnsupportedPlatform;
            const libc = it.next();
            if (it.next() != null) return error.UnsupportedPlatform;
            return .{ .os = os_name, .arch = arch_name, .libc = libc };
        }
    }
    if (builtin.os.tag != .linux) return error.UnsupportedPlatform;
    var uts: linux.utsname = std.mem.zeroes(linux.utsname);
    _ = linux.uname(&uts);
    const machine = std.mem.sliceTo(&uts.machine, 0);
    const arch = machineArch(machine) orelse return error.UnsupportedPlatform;
    const libc = detectLinuxLibc() orelse return error.UnsupportedPlatform;
    return .{ .os = "linux", .arch = arch, .libc = libc };
}

fn runtimeArtifactId(libc: []const u8) []const u8 {
    return if (std.mem.eql(u8, libc, "musl")) "rill-runtime-musl" else "rill-runtime";
}

// ------------------------------------------------------------ signed index

pub const VerifiedIndex = struct {
    parsed: util.Parsed,
    payload: Value,
    canonical_payload: []u8,
    index_sha256: [64]u8,
    /// Trust actually used to validate this index. Runtime handshake probing
    /// must reuse exactly this identity instead of a hard-coded default.
    publisher_key_id: []const u8,
    publisher_public_key: []const u8,
};

pub fn verifyIndexBytes(alloc: Allocator, bytes: []const u8, channel: []const u8) !VerifiedIndex {
    if (bytes.len == 0 or bytes.len > MAX_INDEX_BYTES) return error.ValidationFailed;
    var envelope = util.parse(alloc, bytes) catch return error.ValidationFailed;
    errdefer envelope.deinit();
    if (!util.isObj(envelope.value)) return error.ValidationFailed;
    const payload = util.get(envelope.value, "payload") orelse return error.ValidationFailed;
    const signature_hex = util.getStr(envelope.value, "signature") orelse return error.ValidationFailed;
    if (!util.isObj(payload)) return error.ValidationFailed;

    // Resolve the trust anchor from the signed publisher id first. This is a
    // fixed allow-list: no key enumeration, no key supplied by the index, and
    // no downgrade to comparing SHA-256 as if it were a signature.
    const hooks = testHooks();
    const publisher = util.getStr(payload, "publisherKeyId") orelse return error.ValidationFailed;
    var key_id: []const u8 = undefined;
    var key_hex: []const u8 = undefined;
    if (hooks.trust_override) {
        if (!std.mem.eql(u8, publisher, hooks.trusted_key_id)) return error.ValidationFailed;
        key_id = hooks.trusted_key_id;
        key_hex = hooks.public_key_hex;
    } else {
        key_hex = trustedPublisherKey(publisher) orelse return error.ValidationFailed;
        key_id = publisher;
    }
    const key = try decodeHex(32, key_hex);
    const sig_bytes = try decodeHex(64, signature_hex);
    const sig = Ed25519.Signature.fromBytes(sig_bytes);
    const public_key = Ed25519.PublicKey.fromBytes(key) catch return error.ValidationFailed;
    const canonical = try util.canonicalAlloc(alloc, payload);
    errdefer alloc.free(canonical);
    sig.verifyStrict(canonical, public_key) catch return error.ValidationFailed;

    const schema = util.getInt(payload, "schemaVersion") orelse return error.ValidationFailed;
    if (schema != 3) return error.ValidationFailed;
    const actual_channel = util.getStr(payload, "channel") orelse return error.ValidationFailed;
    if (channel.len != 0 and !std.mem.eql(u8, actual_channel, channel)) return error.ValidationFailed;
    const artifacts = util.get(payload, "artifacts") orelse return error.ValidationFailed;
    if (!util.isArr(artifacts) or artifacts.array.items.len == 0) return error.ValidationFailed;
    for (artifacts.array.items) |artifact| try validateArtifactShape(artifact);
    return .{
        .parsed = envelope,
        .payload = payload,
        .canonical_payload = canonical,
        .index_sha256 = util.sha256Hex(canonical),
        .publisher_key_id = key_id,
        .publisher_public_key = key_hex,
    };
}

fn requireString(obj: Value, key: []const u8) Error![]const u8 {
    const text = util.getStr(obj, key) orelse return error.ValidationFailed;
    if (text.len == 0) return error.ValidationFailed;
    return text;
}

fn requireInt(obj: Value, key: []const u8) Error!i64 {
    return util.getInt(obj, key) orelse return error.ValidationFailed;
}

fn validateArtifactShape(artifact: Value) Error!void {
    if (!util.isObj(artifact)) return error.ValidationFailed;
    const kind = try requireString(artifact, "kind");
    if (!eqlAny(kind, &.{ "runtime", "model", "handler", "pm-adapter" }))
        return error.ValidationFailed;
    const id = try requireString(artifact, "id");
    if (!isId(id)) return error.ValidationFailed;
    const version = try requireString(artifact, "version");
    _ = try parseSemver(version);
    const url = try requireString(artifact, "url");
    _ = try validateArtifactUrl(url);
    const sha = try requireString(artifact, "sha256");
    if (!isSha256(sha)) return error.ValidationFailed;
    const size = try requireInt(artifact, "size");
    if (size < 0 or @as(u64, @intCast(size)) > MAX_SAFE_INTEGER) return error.ValidationFailed;
    if (std.mem.eql(u8, kind, "runtime") or std.mem.eql(u8, kind, "pm-adapter")) {
        const target_os = try requireString(artifact, "targetOs");
        _ = try requireString(artifact, "targetArch");
        if (std.mem.eql(u8, target_os, "linux")) {
            const libc = try requireString(artifact, "targetLibc");
            if (!std.mem.eql(u8, libc, "gnu") and !std.mem.eql(u8, libc, "musl"))
                return error.ValidationFailed;
        }
        if (std.mem.eql(u8, kind, "pm-adapter")) {
            _ = try requireInt(artifact, "pmAdapterProtocolVersion");
        } else {
            _ = try requireInt(artifact, "runtimeApiVersion");
        }
    } else if (std.mem.eql(u8, kind, "model")) {
        _ = try requireInt(artifact, "runtimeApiVersion");
    } else if (std.mem.eql(u8, kind, "handler")) {
        _ = try requireInt(artifact, "runtimeApiVersion");
        _ = try requireInt(artifact, "handlerApiVersion");
        const minimum = try requireString(artifact, "minRuntimeVersion");
        _ = try parseSemver(minimum);
    }
}

pub fn selectRuntime(payload: Value, platform: Platform, api: i64) Error!Value {
    const artifacts = util.get(payload, "artifacts") orelse return error.ValidationFailed;
    const wanted_id = runtimeArtifactId(platform.libc orelse return error.UnsupportedPlatform);
    var found: ?Value = null;
    var count: usize = 0;
    for (artifacts.array.items) |artifact| {
        if (!std.mem.eql(u8, util.getStr(artifact, "kind") orelse "", "runtime")) continue;
        if (!std.mem.eql(u8, util.getStr(artifact, "targetOs") orelse "", platform.os)) continue;
        if (!std.mem.eql(u8, util.getStr(artifact, "targetArch") orelse "", platform.arch)) continue;
        if (std.mem.eql(u8, platform.os, "linux")) {
            if (!std.mem.eql(u8, util.getStr(artifact, "targetLibc") orelse "", platform.libc.?)) continue;
        }
        if (!std.mem.eql(u8, util.getStr(artifact, "id") orelse "", wanted_id)) continue;
        if (util.getInt(artifact, "runtimeApiVersion") != api) continue;
        found = artifact;
        count += 1;
    }
    if (count != 1) return error.ValidationFailed;
    return found.?;
}

pub fn selectNamed(payload: Value, kind: []const u8, id: []const u8) Error!Value {
    var found: ?Value = null;
    var count: usize = 0;
    for (util.get(payload, "artifacts").?.array.items) |artifact| {
        if (std.mem.eql(u8, util.getStr(artifact, "kind") orelse "", kind) and
            std.mem.eql(u8, util.getStr(artifact, "id") orelse "", id))
        {
            found = artifact;
            count += 1;
        }
    }
    if (count != 1) return error.ValidationFailed;
    return found.?;
}

pub fn selectHandshakePacks(payload: Value, runtime: Value) Error!struct { model: Value, handler: Value } {
    const api = util.getInt(runtime, "runtimeApiVersion") orelse return error.ValidationFailed;
    const runtime_version = util.getStr(runtime, "version") orelse return error.ValidationFailed;
    const model = try selectNamed(payload, "model", "rillml.example.default");
    const handler = try selectNamed(payload, "handler", "rillml.echo.handler");
    if (util.getInt(model, "runtimeApiVersion") != api or
        util.getInt(handler, "runtimeApiVersion") != api) return error.ValidationFailed;
    if (util.getInt(handler, "handlerApiVersion") != 1) return error.ValidationFailed;
    const minimum = util.getStr(handler, "minRuntimeVersion") orelse return error.ValidationFailed;
    if ((try compareSemver(minimum, runtime_version)) == .gt) return error.ValidationFailed;
    return .{ .model = model, .handler = handler };
}

pub fn verifyArtifactFile(path: []const u8, artifact: Value) Error!void {
    const want_size = util.getInt(artifact, "size") orelse return error.ValidationFailed;
    if (want_size < 0) return error.ValidationFailed;
    const f = fs.openReadNoFollow(path) catch return error.ValidationFailed;
    defer f.close();
    const st = fs.fdStat(f) catch return error.ValidationFailed;
    if (!linux.S.ISREG(st.mode) or st.size != @as(u64, @intCast(want_size)))
        return error.ValidationFailed;
    const got = fs.fdSha256(f) catch return error.ValidationFailed;
    const want = util.getStr(artifact, "sha256") orelse return error.ValidationFailed;
    if (!std.mem.eql(u8, &got, want)) return error.ValidationFailed;
}

// ------------------------------------------------------- direct child process

const ProcessResult = struct {
    exit_code: i32,
    stdout: []u8,
    stderr: []u8,
};

fn zDup(alloc: Allocator, text: []const u8) ![*:0]u8 {
    const out = try alloc.allocSentinel(u8, text.len, 0);
    @memcpy(out, text);
    return out.ptr;
}

const ChildOptions = struct {
    argv: []const []const u8,
    deadline_ms: u64,
    requests: []const []const u8 = &.{},
    stop_after_lines: ?usize = null,
    capture_stdout: bool = true,
    body_fd: ?linux.fd_t = null,
    body_limit: ?u64 = null,
    max_output: usize = MAX_PROCESS_OUTPUT,
};

fn makePipe() ![2]linux.fd_t {
    var p: [2]linux.fd_t = undefined;
    // Children inherit blocking stdio; the parent flips only its own ends
    // after fork. O_NONBLOCK is an open-file-description flag, so setting it
    // before fork would make a runtime's large writes fail with EAGAIN.
    const rc = linux.pipe2(&p, .{ .CLOEXEC = true });
    switch (linux.errno(rc)) {
        .SUCCESS => return p,
        else => return error.DownloadFailed,
    }
}

fn setParentNonblocking(fd: linux.fd_t) void {
    const nonblock: usize = @as(usize, 1) << @bitOffsetOf(linux.O, "NONBLOCK");
    _ = linux.fcntl(fd, linux.F.SETFL, nonblock);
}

fn closeFd(fd: linux.fd_t) void {
    _ = linux.close(fd);
}

/// fork/exec with pre-built argv. No shell is involved and no untrusted string
/// is ever interpreted by a command interpreter. The child becomes a process
/// group leader so timeout cleanup also reaches helpers it spawned.
fn runChild(alloc: Allocator, opt: ChildOptions) Error!ProcessResult {
    if (opt.argv.len == 0) return error.BadUsage;
    const argv_z = try alloc.allocSentinel(?[*:0]const u8, opt.argv.len, null);
    for (opt.argv, 0..) |arg, i| argv_z[i] = try zDup(alloc, arg);
    argv_z[opt.argv.len] = null;
    const exe_z = try zDup(alloc, opt.argv[0]);

    var stdin_pipe: ?[2]linux.fd_t = null;
    if (opt.requests.len != 0) stdin_pipe = try makePipe();
    const stdout_pipe = if (opt.capture_stdout) try makePipe() else null;
    const stderr_pipe = try makePipe();
    const devnull_rc = linux.openat(linux.AT.FDCWD, "/dev/null", .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
    if (linux.errno(devnull_rc) != .SUCCESS) return error.ProbeFailed;
    const devnull: linux.fd_t = @intCast(devnull_rc);

    const pid_rc = linux.fork();
    if (linux.errno(pid_rc) != .SUCCESS) return error.ProbeFailed;
    if (pid_rc == 0) {
        _ = linux.setpgid(0, 0);
        if (stdin_pipe) |p| {
            _ = linux.dup2(p[0], 0);
        } else _ = linux.dup2(devnull, 0);
        if (stdout_pipe) |p| {
            _ = linux.dup2(p[1], 1);
        } else _ = linux.dup2(devnull, 1);
        _ = linux.dup2(stderr_pipe[1], 2);
        if (opt.body_fd) |fd| {
            // dup2 clears CLOEXEC when oldfd == newfd only if the descriptor
            // did not already lack it; explicitly install a non-CLOEXEC copy.
            if (fd > 2) {
                _ = linux.fcntl(fd, linux.F.SETFD, 0);
            }
            const limit = linux.rlimit{ .cur = opt.body_limit orelse MAX_ARTIFACT_BYTES, .max = opt.body_limit orelse MAX_ARTIFACT_BYTES };
            _ = linux.setrlimit(.FSIZE, &limit);
        }
        if (stdin_pipe) |p| for (p) |fd| if (fd > 2 and fd != (opt.body_fd orelse -1)) closeFd(fd);
        if (stdout_pipe) |p| for (p) |fd| if (fd > 2 and fd != (opt.body_fd orelse -1)) closeFd(fd);
        for (stderr_pipe) |fd| if (fd > 2 and fd != (opt.body_fd orelse -1)) closeFd(fd);
        if (devnull > 2) closeFd(devnull);
        _ = linux.execve(exe_z, argv_z.ptr, util.execEnv());
        linux.exit(127);
    }
    const pid: i32 = @intCast(pid_rc);
    _ = linux.setpgid(pid, pid);
    closeFd(devnull);
    if (stdin_pipe) |p| {
        closeFd(p[0]);
        setParentNonblocking(p[1]);
    }
    if (stdout_pipe) |p| {
        closeFd(p[1]);
        setParentNonblocking(p[0]);
    }
    closeFd(stderr_pipe[1]);
    setParentNonblocking(stderr_pipe[0]);

    var stdout = std.array_list.Managed(u8).init(alloc);
    errdefer stdout.deinit();
    var stderr = std.array_list.Managed(u8).init(alloc);
    errdefer stderr.deinit();
    var wire = std.array_list.Managed(u8).init(alloc);
    defer wire.deinit();
    for (opt.requests) |request| {
        try wire.appendSlice(request);
        try wire.append('\n');
    }
    var in_fd = if (stdin_pipe) |p| p[1] else null;
    var out_fd = if (stdout_pipe) |p| p[0] else null;
    var err_fd: ?linux.fd_t = stderr_pipe[0];
    const pending = wire.items;
    var pending_off: usize = 0;
    var reaped = false;
    var status: i32 = 0;
    var timed_out = false;
    var too_large = false;
    var stopped_after_lines = false;
    var stdout_lines: usize = 0;
    const started = util.nowMillis();

    defer {
        if (in_fd) |fd| closeFd(fd);
        if (out_fd) |fd| closeFd(fd);
        if (err_fd) |fd| closeFd(fd);
    }

    while (true) {
        const elapsed = @as(u64, @intCast(@max(0, util.nowMillis() - started)));
        if (elapsed >= opt.deadline_ms) {
            timed_out = true;
            _ = linux.kill(-pid, .KILL);
        }
        if (too_large) _ = linux.kill(-pid, .KILL);

        var fds: [3]linux.pollfd = undefined;
        var nfds: usize = 0;
        if (in_fd != null and pending_off < pending.len) {
            fds[nfds] = .{ .fd = in_fd.?, .events = linux.POLL.OUT, .revents = 0 };
            nfds += 1;
        }
        if (out_fd != null) {
            fds[nfds] = .{ .fd = out_fd.?, .events = linux.POLL.IN, .revents = 0 };
            nfds += 1;
        }
        if (err_fd != null) {
            fds[nfds] = .{ .fd = err_fd.?, .events = linux.POLL.IN, .revents = 0 };
            nfds += 1;
        }
        if (nfds > 0 and !timed_out and !too_large) {
            const prc = linux.poll(fds[0..nfds].ptr, nfds, 10);
            if (linux.errno(prc) != .SUCCESS and linux.errno(prc) != .INTR) {
                _ = linux.kill(-pid, .KILL);
                return error.ProbeFailed;
            }
        }

        if (in_fd) |fd| {
            if (pending_off < pending.len) {
                const wrc = linux.write(fd, pending.ptr + pending_off, pending.len - pending_off);
                switch (linux.errno(wrc)) {
                    .SUCCESS => if (wrc > 0) {
                        pending_off += wrc;
                        if (pending_off == pending.len) {
                            closeFd(fd);
                            in_fd = null;
                        }
                    },
                    .AGAIN, .INTR => {},
                    .PIPE => {
                        closeFd(fd);
                        in_fd = null;
                    },
                    else => {
                        closeFd(fd);
                        in_fd = null;
                    },
                }
            }
        }

        var read_buf: [16 * 1024]u8 = undefined;
        inline for (&.{ &out_fd, &err_fd }, 0..) |fd_ptr, which| {
            if (fd_ptr.*) |fd| {
                const rc = linux.read(fd, &read_buf, read_buf.len);
                switch (linux.errno(rc)) {
                    .SUCCESS => {
                        if (rc == 0) {
                            closeFd(fd);
                            fd_ptr.* = null;
                        } else {
                            const n: usize = rc;
                            const list = if (which == 0) &stdout else &stderr;
                            const cap = if (which == 0) opt.max_output else 64 * 1024;
                            if (list.items.len + n > cap) {
                                too_large = true;
                                _ = linux.kill(-pid, .KILL);
                            } else {
                                list.appendSlice(read_buf[0..n]) catch return error.ProbeFailed;
                                if (which == 0) {
                                    for (read_buf[0..n]) |c| if (c == '\n') {
                                        stdout_lines += 1;
                                        if (opt.stop_after_lines) |limit| if (stdout_lines >= limit) {
                                            stopped_after_lines = true;
                                            _ = linux.kill(-pid, .KILL);
                                        };
                                    };
                                }
                            }
                        }
                    },
                    .AGAIN, .INTR => {},
                    else => {
                        closeFd(fd);
                        fd_ptr.* = null;
                    },
                }
            }
        }

        if (!reaped) {
            const wrc = linux.waitpid(pid, &status, 1); // WNOHANG
            if (linux.errno(wrc) == .SUCCESS and wrc == @as(usize, @intCast(pid))) {
                reaped = true;
            }
        }
        if (stopped_after_lines and reaped) break;
        if (reaped and out_fd == null and err_fd == null) break;
        if (reaped and nfds == 0) break;
        if ((timed_out or too_large) and reaped and out_fd == null and err_fd == null) break;
    }
    if (!reaped) {
        _ = linux.kill(-pid, .KILL);
        _ = linux.waitpid(pid, &status, 0);
    }
    if (timed_out or too_large) return error.ProbeFailed;
    const exited = (status & 0x7f) == 0;
    const code: i32 = if (exited) (status >> 8) & 0xff else -1;
    return .{
        .exit_code = code,
        .stdout = try stdout.toOwnedSlice(),
        .stderr = try stderr.toOwnedSlice(),
    };
}

// ---------------------------------------------------------------- downloads

const FetchResult = struct {
    http_status: i32,
    redirect: ?[]const u8,
    curl_exit: i32,
};

fn curlArgs(alloc: Allocator, url: []const u8, body_fd: linux.fd_t, max_bytes: u64, remaining_ms: u64) ![][]const u8 {
    var args = std.array_list.Managed([]const u8).init(alloc);
    const h = testHooks();
    try args.append(h.curl);
    try args.append("--disable");
    try args.append("--silent");
    try args.append("--show-error");
    try args.append("--no-progress-meter");
    try args.append("--globoff");
    try args.append("--proto");
    try args.append("=https");
    try args.append("--proto-redir");
    try args.append("=https");
    try args.append("--max-redirs");
    try args.append("0");
    try args.append("--connect-timeout");
    try args.append("10");
    const seconds = @max(1, (remaining_ms + 999) / 1000);
    const max_time = try std.fmt.allocPrint(alloc, "{d}", .{seconds});
    try args.append("--max-time");
    try args.append(max_time);
    const max_filesize = try std.fmt.allocPrint(alloc, "{d}", .{max_bytes});
    try args.append("--max-filesize");
    try args.append(max_filesize);
    try args.append("--user-agent");
    try args.append("rill-xray-agent/1.0");
    if (h.curl_ca) |ca| {
        try args.append("--cacert");
        try args.append(ca);
    }
    try args.append("--output");
    try args.append(try std.fmt.allocPrint(alloc, "/dev/fd/{d}", .{body_fd}));
    try args.append("--write-out");
    try args.append("%{http_code} %{redirect_url}");
    try args.append(url);
    return args.toOwnedSlice();
}

fn parseWriteOut(bytes: []const u8) FetchResult {
    var status: i32 = 0;
    var redirect: ?[]const u8 = null;
    if (bytes.len >= 3) status = std.fmt.parseInt(i32, bytes[0..3], 10) catch 0;
    if (bytes.len > 4) {
        const tail = std.mem.trim(u8, bytes[4..], " \r\n\t");
        if (tail.len != 0) redirect = tail;
    }
    return .{ .http_status = status, .redirect = redirect, .curl_exit = 0 };
}

fn fetchOne(alloc: Allocator, url: []const u8, body: fs.Fd, max_bytes: u64, remaining_ms: u64) Error!FetchResult {
    _ = body.seekTo(0) catch return error.DownloadFailed;
    switch (linux.errno(linux.ftruncate(body.fd, 0))) {
        .SUCCESS => {},
        else => return error.DownloadFailed,
    }
    const args = try curlArgs(alloc, url, body.fd, max_bytes, remaining_ms);
    const child = runChild(alloc, .{
        .argv = args,
        .deadline_ms = @max(1, remaining_ms),
        .capture_stdout = true,
        .body_fd = body.fd,
        .body_limit = max_bytes,
        .max_output = 8192,
    }) catch return error.DownloadFailed;
    var result = parseWriteOut(child.stdout);
    result.curl_exit = child.exit_code;
    if (child.exit_code != 0) {
        // A write-out line can be emitted before a later transfer error. It
        // must never turn a truncated/failed response into HTTP success.
        result.http_status = 0;
        result.redirect = null;
        return result;
    }
    if (result.http_status == 0) result.http_status = 599;
    return result;
}

fn retryableStatus(status: i32) bool {
    return status == 408 or status == 425 or status == 429 or
        status == 500 or status == 502 or status == 503 or status == 504;
}

/// Fetch one URL with an overall deadline and bounded attempts. Redirect
/// targets are validated natively before another request; curl never follows
/// redirects itself. `body` is an unlinked regular file or staging temp file.
pub fn fetch(alloc: Allocator, initial_url: []const u8, body: fs.Fd, max_bytes: u64) Error!void {
    _ = try validateArtifactUrl(initial_url);
    const timeout_ms = testHooks().download_timeout_ms;
    const started = util.nowMillis();
    var attempt: u32 = 1;
    while (attempt <= DOWNLOAD_ATTEMPTS) : (attempt += 1) {
        var url = initial_url;
        var redirects: usize = 0;
        var retry = false;
        while (true) {
            const elapsed = @as(u64, @intCast(@max(0, util.nowMillis() - started)));
            if (elapsed >= timeout_ms) return error.DownloadFailed;
            const result = try fetchOne(alloc, url, body, max_bytes, timeout_ms - elapsed);
            if (result.http_status >= 300 and result.http_status < 400) {
                if (redirects >= MAX_REDIRECTS) return error.DownloadFailed;
                const location = result.redirect orelse return error.DownloadFailed;
                url = try resolveRedirect(alloc, url, location);
                _ = try validateArtifactUrl(url);
                redirects += 1;
                continue;
            }
            if (result.http_status < 200 or result.http_status >= 300) {
                const network_retry = result.http_status == 0;
                if ((network_retry or retryableStatus(result.http_status)) and attempt < DOWNLOAD_ATTEMPTS) {
                    retry = true;
                    break;
                }
                return error.DownloadFailed;
            }
            const size = body.size() catch return error.DownloadFailed;
            if (size > max_bytes) return error.DownloadFailed;
            _ = body.sync() catch return error.DownloadFailed;
            return;
        }
        if (retry) {
            const shift: u6 = @intCast(@min(attempt - 1, 4));
            const backoff: u64 = @min(8000, (@as(u64, 1) << shift) * 500);
            const elapsed = @as(u64, @intCast(@max(0, util.nowMillis() - started)));
            if (elapsed >= timeout_ms) return error.DownloadFailed;
            util.sleepMillis(@min(backoff, timeout_ms - elapsed));
        }
    }
    return error.DownloadFailed;
}

pub fn fetchIndexAlloc(alloc: Allocator) ![]u8 {
    const memfd_rc = linux.memfd_create("rillml-index", 2); // MFD_CLOEXEC
    if (linux.errno(memfd_rc) != .SUCCESS) return error.DownloadFailed;
    const f = fs.Fd{ .fd = @intCast(memfd_rc) };
    defer f.close();
    const hooks = testHooks();
    try fetch(alloc, hooks.index_url, f, MAX_INDEX_BYTES);
    const size = f.size() catch return error.DownloadFailed;
    if (size > MAX_INDEX_BYTES) return error.DownloadFailed;
    try f.seekTo(0);
    return f.readToEndAlloc(alloc, MAX_INDEX_BYTES + 1) catch return error.DownloadFailed;
}

/// Create a fresh, unpredictable O_EXCL staging file. The caller renames it
/// only after checksum verification; failed downloads unlink it.
pub const StagingFile = struct {
    dir: []const u8,
    path: []u8,
    fd: fs.Fd,
    active: bool = true,

    pub fn close(self: *StagingFile) void {
        if (self.active) {
            self.fd.close();
            self.active = false;
        }
    }

    pub fn discard(self: *StagingFile) void {
        if (self.active) {
            self.fd.close();
            self.active = false;
        }
        fs.unlink(self.path);
    }
};

pub fn createStaging(alloc: Allocator, dir: []const u8, filename: []const u8) !StagingFile {
    if (!isSafeComponent(filename)) return error.ValidationFailed;
    try safeMkdirTree(dir);
    try rejectAncestorSymlinks(dir);
    var random: [12]u8 = undefined;
    util.randomBytes(&random);
    const token = std.fmt.bytesToHex(random, .lower);
    const path = try std.fmt.allocPrint(alloc, "{s}/.{s}.download.{s}", .{ dir, filename, token });
    const z = try zDup(alloc, path);
    const rc = linux.openat(linux.AT.FDCWD, z, .{
        .ACCMODE = .RDWR,
        .CREAT = true,
        .EXCL = true,
        .NOFOLLOW = true,
        .CLOEXEC = true,
    }, 0o750);
    if (linux.errno(rc) != .SUCCESS) return error.DownloadFailed;
    return .{ .dir = dir, .path = path, .fd = .{ .fd = @intCast(rc) } };
}

fn rejectAncestorSymlinks(path: []const u8) Error!void {
    if (path.len == 0 or path[0] != '/') return error.UnsafePath;
    var i: usize = 1;
    while (i <= path.len) : (i += 1) {
        if (i != path.len and path[i] != '/') continue;
        const partial = path[0..i];
        const st = fs.statNoFollow(partial) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return error.UnsafePath,
        };
        if (!linux.S.ISDIR(st.mode)) return error.UnsafePath;
    }
}

fn safeMkdirTree(path: []const u8) Error!void {
    try rejectAncestorSymlinks(path);
    fs.mkdirp(path) catch return error.UnsafePath;
    try rejectAncestorSymlinks(path);
}

fn isSafeComponent(name: []const u8) bool {
    return name.len > 0 and name.len <= 200 and
        !std.mem.eql(u8, name, ".") and !std.mem.eql(u8, name, "..") and
        std.mem.indexOfAny(u8, name, "/\\\x00") == null;
}

fn artifactFilename(url: []const u8) Error![]const u8 {
    const parsed = try validateHttpsUrl(url, testHooks().allow_artifact_localhost);
    const path_start = std.mem.indexOfScalarPos(u8, url, parsed.origin_end, '/') orelse return error.ValidationFailed;
    var path = url[path_start..];
    if (std.mem.indexOfScalar(u8, path, '?')) |q| path = path[0..q];
    const name = std.fs.path.basename(path);
    if (!isSafeComponent(name)) return error.ValidationFailed;
    return name;
}

pub fn downloadArtifact(alloc: Allocator, artifact: Value, staging_dir: []const u8) ![]u8 {
    const url = util.getStr(artifact, "url") orelse return error.ValidationFailed;
    const size = util.getInt(artifact, "size") orelse return error.ValidationFailed;
    if (size <= 0 or size > MAX_ARTIFACT_BYTES) return error.ValidationFailed;
    const name = try artifactFilename(url);
    var staged = try createStaging(alloc, staging_dir, name);
    errdefer staged.discard();
    try fetch(alloc, url, staged.fd, @intCast(size));
    const actual_size = staged.fd.size() catch return error.ValidationFailed;
    if (actual_size != @as(u64, @intCast(size))) return error.ValidationFailed;
    const digest = fs.fdSha256(staged.fd) catch return error.ValidationFailed;
    const expected = util.getStr(artifact, "sha256") orelse return error.ValidationFailed;
    if (!std.mem.eql(u8, &digest, expected)) return error.ValidationFailed;
    staged.fd.setModeStrict(0o750) catch return error.DownloadFailed;
    staged.fd.sync() catch return error.DownloadFailed;
    staged.close();
    const target = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ staging_dir, name });
    if (fs.isSymlink(target)) return error.ValidationFailed;
    fs.rename(staged.path, target) catch return error.DownloadFailed;
    fs.fsyncDir(staging_dir) catch return error.DownloadFailed;
    try verifyArtifactFile(target, artifact);
    return target;
}

// ------------------------------------------------------------- managed tree

const Paths = struct {
    root: []const u8,
    lock: []u8,
    state: []u8,
    current_dir: []u8,
    current: []u8,
    rollback_dir: []u8,
    rollback: []u8,
    staging_dir: []u8,

    fn init(alloc: Allocator, root: []const u8) !Paths {
        return .{
            .root = root,
            .lock = try std.fmt.allocPrint(alloc, "{s}/.lifecycle.lock", .{root}),
            .state = try std.fmt.allocPrint(alloc, "{s}/state.json", .{root}),
            .current_dir = try std.fmt.allocPrint(alloc, "{s}/current", .{root}),
            .current = try std.fmt.allocPrint(alloc, "{s}/current/rill-runtime", .{root}),
            .rollback_dir = try std.fmt.allocPrint(alloc, "{s}/rollback", .{root}),
            .rollback = try std.fmt.allocPrint(alloc, "{s}/rollback/rill-runtime", .{root}),
            .staging_dir = try std.fmt.allocPrint(alloc, "{s}/staging", .{root}),
        };
    }
};

const State = struct {
    parsed: ?util.Parsed = null,
    value: Value = util.nul(),
    present: bool = false,
};

fn stateSafe(st: fs.Stat) bool {
    if (!linux.S.ISREG(st.mode) or st.mode & 0o022 != 0) return false;
    if (linux.geteuid() == 0 and st.uid != 0) return false;
    return true;
}

fn readState(alloc: Allocator, paths: Paths, strict: bool) Error!State {
    const st = fs.statNoFollow(paths.state) catch |err| switch (err) {
        error.FileNotFound => return .{},
        else => if (strict) return error.StateInvalid else return .{},
    };
    if (!stateSafe(st)) {
        if (strict) return error.StateInvalid;
        return .{};
    }
    const f = fs.openReadNoFollow(paths.state) catch {
        if (strict) return error.StateInvalid;
        return .{};
    };
    defer f.close();
    const opened_st = fs.fdStat(f) catch {
        if (strict) return error.StateInvalid;
        return .{};
    };
    if (!stateSafe(opened_st)) {
        if (strict) return error.StateInvalid;
        return .{};
    }
    const bytes = f.readToEndAlloc(alloc, 4 * 1024 * 1024) catch {
        if (strict) return error.StateInvalid;
        return .{};
    };
    defer alloc.free(bytes);
    var parsed = util.parse(alloc, bytes) catch {
        if (strict) return error.StateInvalid;
        return .{};
    };
    if (!util.isObj(parsed.value)) {
        parsed.deinit();
        if (strict) return error.StateInvalid;
        return .{};
    }
    const owned = util.clone(alloc, parsed.value) catch return error.StateInvalid;
    parsed.deinit();
    return .{ .value = owned, .present = true };
}

fn verifiedManagedFile(root: []const u8, path: []const u8, record: ?Value) bool {
    const rec = record orelse return false;
    // Reuse the runtime's exact size/mode/digest/root ownership rules.
    return @import("rillml.zig").verifiedFile(util.scratch(), root, path, rec) catch false;
}

fn pendingTransactions(alloc: Allocator, root: []const u8) Error!bool {
    const names = fs.listNamesStrict(alloc, root) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return error.RecoveryRequired,
    };
    for (names) |name| if (std.mem.startsWith(u8, name, ".txn-")) return true;
    return false;
}

const LifecycleLock = struct {
    inner: fs.FileLock,

    fn acquire(paths: Paths, shared: bool, create_root: bool) Error!?LifecycleLock {
        if (shared and !fs.exists(paths.lock)) return null;
        if (create_root) {
            try safeMkdirTree(paths.root);
            fs.mkdirp(std.fs.path.dirname(paths.lock).?) catch return error.UnsafePath;
        }
        try rejectAncestorSymlinks(paths.root);
        var waited: u64 = 0;
        while (waited < 10_000) : (waited += 10) {
            const maybe = if (shared)
                fs.FileLock.tryAcquireShared(paths.lock) catch return error.LockBusy
            else
                fs.FileLock.tryAcquire(paths.lock) catch return error.LockBusy;
            if (maybe) |lock| return .{ .inner = lock };
            util.sleepMillis(10);
        }
        return error.LockBusy;
    }

    fn release(self: *LifecycleLock) void {
        self.inner.release();
    }
};

fn ensureManagedDir(path: []const u8, create: bool) Error!void {
    const st = fs.statNoFollow(path) catch |err| switch (err) {
        error.FileNotFound => if (create) {
            fs.mkdirp(path) catch return error.UnsafePath;
            try rejectAncestorSymlinks(path);
            return;
        } else return,
        else => return error.UnsafePath,
    };
    if (!linux.S.ISDIR(st.mode)) return error.UnsafePath;
    try rejectAncestorSymlinks(path);
}

fn fsyncIfDir(path: []const u8) void {
    if (fs.isDirNoFollow(path)) fs.fsyncDir(path) catch {};
}

fn copySnapshot(src: []const u8, dst: []const u8) Error!void {
    const st = fs.statNoFollow(src) catch return error.RecoveryRequired;
    if (!linux.S.ISREG(st.mode) or linux.S.ISLNK(st.mode)) return error.RecoveryRequired;
    const f = fs.openReadNoFollow(src) catch return error.RecoveryRequired;
    defer f.close();
    const bytes = f.readToEndAlloc(util.scratch(), MAX_ARTIFACT_BYTES + 1) catch return error.RecoveryRequired;
    defer util.scratch().free(bytes);
    fs.writeAtomic(dst, bytes, 0o600) catch return error.RecoveryRequired;
}

fn restoreOneSnapshot(txn: []const u8, name: []const u8, destination: []const u8, present: bool) Error!void {
    const backup = try std.fmt.allocPrint(util.scratch(), "{s}/{s}", .{ txn, name });
    if (present) {
        const st = fs.statNoFollow(backup) catch return error.RecoveryRequired;
        if (!linux.S.ISREG(st.mode)) return error.RecoveryRequired;
        const parent = std.fs.path.dirname(destination).?;
        ensureManagedDir(parent, true) catch return error.RecoveryRequired;
        const temp = try std.fmt.allocPrint(util.scratch(), "{s}.restore", .{destination});
        copySnapshot(backup, temp) catch return error.RecoveryRequired;
        fs.chmod(temp, if (std.mem.eql(u8, name, "state")) 0o640 else 0o750);
        fs.rename(temp, destination) catch return error.RecoveryRequired;
    } else {
        fs.unlinkStrict(destination) catch return error.RecoveryRequired;
    }
}

fn restoreTransaction(alloc: Allocator, paths: Paths, txn_name: []const u8) Error!void {
    const txn = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ paths.root, txn_name });
    const st = fs.statNoFollow(txn) catch return error.RecoveryRequired;
    if (!linux.S.ISDIR(st.mode)) return error.RecoveryRequired;
    try rejectAncestorSymlinks(txn);
    const journal_path = try std.fmt.allocPrint(alloc, "{s}/journal.json", .{txn});
    const journal_st = fs.statNoFollow(journal_path) catch |err| switch (err) {
        error.FileNotFound => {
            // No journal means preparation did not complete. No activation
            // may have started yet; removing only this private temp dir is safe.
            fs.removeTree(txn) catch return error.RecoveryRequired;
            return;
        },
        else => return error.RecoveryRequired,
    };
    if (!linux.S.ISREG(journal_st.mode)) return error.RecoveryRequired;
    var parsed = fs.readJson(alloc, journal_path) catch return error.RecoveryRequired;
    defer parsed.deinit();
    const journal = parsed.value;
    if (!util.isObj(journal)) return error.RecoveryRequired;
    const status = util.getStr(journal, "status") orelse return error.RecoveryRequired;
    if (std.mem.eql(u8, status, "committed")) {
        fs.removeTree(txn) catch return error.RecoveryRequired;
        return;
    }
    if (!std.mem.eql(u8, status, "prepared")) return error.RecoveryRequired;
    try restoreOneSnapshot(txn, "current", paths.current, util.getBool(journal, "current") orelse return error.RecoveryRequired);
    try restoreOneSnapshot(txn, "rollback", paths.rollback, util.getBool(journal, "rollback") orelse return error.RecoveryRequired);
    try restoreOneSnapshot(txn, "state", paths.state, util.getBool(journal, "state") orelse return error.RecoveryRequired);
    fsyncIfDir(paths.current_dir);
    fsyncIfDir(paths.rollback_dir);
    fsyncIfDir(paths.root);
    fs.removeTree(txn) catch return error.RecoveryRequired;
    fs.fsyncDir(paths.root) catch return error.RecoveryRequired;
}

fn recoverTransactions(alloc: Allocator, paths: Paths) Error!void {
    const names = fs.listNamesStrict(alloc, paths.root) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return error.RecoveryRequired,
    };
    std.mem.sort([]u8, names, {}, struct {
        fn lt(_: void, a: []u8, b: []u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lt);
    for (names) |name| {
        if (std.mem.startsWith(u8, name, ".txn-")) try restoreTransaction(alloc, paths, name);
    }
}

const Transaction = struct {
    alloc: Allocator,
    paths: Paths,
    dir: []u8,
    journal: Value,
    committed: bool = false,
    finished: bool = false,

    fn begin(alloc: Allocator, paths: Paths) Error!Transaction {
        try safeMkdirTree(paths.root);
        var random: [12]u8 = undefined;
        util.randomBytes(&random);
        const token = std.fmt.bytesToHex(random, .lower);
        const dir = try std.fmt.allocPrint(alloc, "{s}/.txn-{s}", .{ paths.root, token });
        fs.mkdirp(dir) catch return error.RecoveryRequired;
        var journal = util.objAlloc(alloc);
        try util.putStr(&journal, "status", "prepared");
        inline for (.{ "current", "rollback", "state" }) |name| {
            const src = switch (name[0]) {
                'c' => paths.current,
                'r' => paths.rollback,
                else => paths.state,
            };
            const maybe_src_st = fs.statNoFollow(src) catch |err| switch (err) {
                error.FileNotFound => null,
                else => return error.RecoveryRequired,
            };
            if (maybe_src_st) |src_st| {
                if (!linux.S.ISREG(src_st.mode)) return error.RecoveryRequired;
                try util.putBool(&journal, name, true);
                const dst = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ dir, name });
                copySnapshot(src, dst) catch return error.RecoveryRequired;
            } else {
                try util.putBool(&journal, name, false);
            }
        }
        const journal_path = try std.fmt.allocPrint(alloc, "{s}/journal.json", .{dir});
        fs.writeJson(alloc, journal_path, journal, 0o600) catch return error.RecoveryRequired;
        fsyncIfDir(dir);
        fsyncIfDir(paths.root);
        return .{ .alloc = alloc, .paths = paths, .dir = dir, .journal = journal };
    }

    fn commit(self: *Transaction) Error!void {
        crashAt("before-commit");
        try util.putStr(&self.journal, "status", "committed");
        const journal_path = try std.fmt.allocPrint(self.alloc, "{s}/journal.json", .{self.dir});
        fs.writeJson(self.alloc, journal_path, self.journal, 0o600) catch return error.RecoveryRequired;
        fsyncIfDir(self.paths.root);
        crashAt("after-commit");
        fs.removeTree(self.dir) catch return error.RecoveryRequired;
        fs.fsyncDir(self.paths.root) catch return error.RecoveryRequired;
        self.finished = true;
    }

    fn rollback(self: *Transaction) void {
        if (self.finished) return;
        restoreTransaction(self.alloc, self.paths, std.fs.path.basename(self.dir)) catch {};
        self.finished = true;
    }
};

const ProbeOptions = struct {
    expected_version: ?[]const u8 = null,
    expected_model_version: ?[]const u8 = null,
    expected_handler_version: ?[]const u8 = null,
    model_path: ?[]const u8 = null,
    handler_path: ?[]const u8 = null,
    /// Trust identity that validated the release index; passed through to the
    /// runtime handshake so a rotated key is not silently replaced by 001.
    trust_key_id: []const u8 = DEFAULT_PUBLISHER_KEY_ID,
    trust_public_key: []const u8 = DEFAULT_PUBLIC_KEY_HEX,
};

fn expectStringField(obj: Value, key: []const u8, expected: ?[]const u8) bool {
    if (expected) |want| return std.mem.eql(u8, util.getStr(obj, key) orelse "", want);
    return util.getStr(obj, key) != null;
}

pub fn probeRuntime(alloc: Allocator, runtime_path: []const u8, expected: ProbeOptions) Error!Value {
    const st = fs.statNoFollow(runtime_path) catch return error.ProbeFailed;
    if (!linux.S.ISREG(st.mode) or st.mode & 0o111 == 0) return error.ProbeFailed;
    const hooks = testHooks();
    var argv = std.array_list.Managed([]const u8).init(alloc);
    try argv.append(runtime_path);
    const handshake = expected.model_path != null and expected.handler_path != null;
    if (handshake) {
        try argv.append("serve");
        try argv.append("--pack");
        try argv.append(expected.model_path.?);
        try argv.append("--model-trust-key");
        try argv.append(try std.fmt.allocPrint(alloc, "{s}={s}", .{ expected.trust_key_id, expected.trust_public_key }));
        try argv.append("--handler");
        try argv.append(expected.handler_path.?);
        try argv.append("--handler-trust-key");
        try argv.append(try std.fmt.allocPrint(alloc, "{s}={s}", .{ expected.trust_key_id, expected.trust_public_key }));
    } else try argv.append("--help");

    if (!handshake) {
        const child = try runChild(alloc, .{ .argv = argv.items, .deadline_ms = hooks.probe_timeout_ms });
        if (child.exit_code != 0) return error.ProbeFailed;
        var out = util.objAlloc(alloc);
        try util.putStr(&out, "probe", "lightweight");
        try util.putBool(&out, "executes", true);
        try util.putInt(&out, "exitCode", 0);
        return out;
    }

    var hello = util.objAlloc(alloc);
    try util.putStr(&hello, "method", "handshake");
    try util.putStr(&hello, "requestId", "rillml-probe-handshake");
    try util.putInt(&hello, "apiVersion", SUPPORTED_API_VERSION);
    try util.putStr(&hello, "clientName", "rill-xray-agent");
    try util.putStr(&hello, "clientVersion", "1.0.1");
    var health = util.objAlloc(alloc);
    try util.putStr(&health, "method", "health");
    try util.putStr(&health, "requestId", "rillml-probe-health");
    try util.putInt(&health, "apiVersion", SUPPORTED_API_VERSION);
    const hello_bytes = try util.canonicalAlloc(alloc, hello);
    const health_bytes = try util.canonicalAlloc(alloc, health);
    const child = try runChild(alloc, .{
        .argv = argv.items,
        .deadline_ms = hooks.probe_timeout_ms,
        .requests = &.{ hello_bytes, health_bytes },
        .stop_after_lines = 2,
        .max_output = MAX_IPC_LINE_BYTES * 2 + 2,
    });
    var lines = std.mem.splitScalar(u8, child.stdout, '\n');
    const hello_line = lines.next() orelse return error.ProbeFailed;
    const health_line = lines.next() orelse return error.ProbeFailed;
    if (hello_line.len + 1 > MAX_IPC_LINE_BYTES or health_line.len + 1 > MAX_IPC_LINE_BYTES)
        return error.ProbeFailed;
    var hello_parsed = util.parse(alloc, hello_line) catch return error.ProbeFailed;
    defer hello_parsed.deinit();
    var health_parsed = util.parse(alloc, health_line) catch return error.ProbeFailed;
    defer health_parsed.deinit();
    const h = hello_parsed.value;
    const cap = util.get(h, "effectiveCapabilities");
    const caps_ok = cap != null and util.isArr(cap.?) and cap.?.array.items.len > 0;
    const hello_ok = std.mem.eql(u8, util.getStr(h, "kind") orelse "", "handshake") and
        std.mem.eql(u8, util.getStr(h, "requestId") orelse "", "rillml-probe-handshake") and
        util.getInt(h, "apiVersion") == SUPPORTED_API_VERSION and
        expectStringField(h, "runtimeVersion", expected.expected_version) and
        expectStringField(h, "modelPackVersion", expected.expected_model_version) and
        expectStringField(h, "handlerVersion", expected.expected_handler_version) and caps_ok;
    const hp = health_parsed.value;
    const health_ok = std.mem.eql(u8, util.getStr(hp, "kind") orelse "", "health") and
        std.mem.eql(u8, util.getStr(hp, "requestId") orelse "", "rillml-probe-health") and
        util.getInt(hp, "apiVersion") == SUPPORTED_API_VERSION and
        util.getBool(hp, "healthy") == true;
    if (!hello_ok or !health_ok) return error.ProbeFailed;
    var out = util.objAlloc(alloc);
    try util.putStr(&out, "probe", "handshake");
    try util.putBool(&out, "executes", true);
    inline for (.{ "runtimeVersion", "modelPackId", "handlerId" }) |key| {
        if (util.get(h, key)) |v| try util.put(&out, key, try util.clone(alloc, v)) else try util.put(&out, key, .null);
    }
    try util.put(&out, "effectiveCapabilities", try util.clone(alloc, cap.?));
    var checks = util.objAlloc(alloc);
    try util.putBool(&checks, "kind", std.mem.eql(u8, util.getStr(h, "kind") orelse "", "handshake"));
    try util.putBool(&checks, "requestId", true);
    try util.putBool(&checks, "apiVersion", true);
    try util.putBool(&checks, "runtimeVersion", true);
    try util.putBool(&checks, "modelPackVersion", true);
    try util.putBool(&checks, "handlerVersion", true);
    try util.putBool(&checks, "capabilities", caps_ok);
    try util.put(&out, "checks", checks);
    return out;
}

fn serviceGid() ?u32 {
    if (linux.geteuid() != 0) return null;
    const data = fs.readFileAlloc(util.scratch(), "/etc/group", 4 * 1024 * 1024) catch return null;
    defer util.scratch().free(data);
    var lines = std.mem.splitScalar(u8, data, '\n');
    while (lines.next()) |line| {
        var fields = std.mem.splitScalar(u8, line, ':');
        const name = fields.next() orelse continue;
        if (!std.mem.eql(u8, name, "rill-xray-agent")) continue;
        _ = fields.next() orelse continue;
        const gid_text = fields.next() orelse continue;
        return std.fmt.parseInt(u32, gid_text, 10) catch null;
    }
    return null;
}

fn chownManaged(path: []const u8, gid: u32) void {
    var buf: [4096]u8 = undefined;
    if (path.len + 1 > buf.len) return;
    @memcpy(buf[0..path.len], path);
    buf[path.len] = 0;
    const z: [*:0]const u8 = @ptrCast(&buf);
    _ = linux.chown(z, 0, gid);
}

fn ensureGroupReadable(paths: Paths) void {
    // Best effort exactly like the Python implementation: non-root test
    // sandboxes may not chown, but chmod remains effective.
    const targets = [_][]const u8{
        paths.root, paths.current_dir, paths.rollback_dir, paths.staging_dir,
        paths.lock, paths.state,       paths.current,      paths.rollback,
    };
    const modes = [_]u32{ 0o2750, 0o2750, 0o2750, 0o2750, 0o640, 0o640, 0o750, 0o750 };
    const gid = serviceGid();
    for (targets, 0..) |path, i| {
        fs.chmod(path, modes[i]);
        if (gid) |g| chownManaged(path, g);
    }
}

fn platformValue(alloc: Allocator, platform: Platform) !Value {
    var p = util.objAlloc(alloc);
    try util.putStr(&p, "os", platform.os);
    try util.putStr(&p, "arch", platform.arch);
    if (platform.libc) |libc| {
        try util.putStr(&p, "libc", libc);
    } else try util.put(&p, "libc", .null);
    return p;
}

fn installedInfo(alloc: Allocator, state: Value, version_key: []const u8, artifact_key: []const u8, record_key: []const u8, path: []const u8, include_probe: bool) !?Value {
    const version = util.getStr(state, version_key) orelse return null;
    if (version.len == 0) return null;
    const record = util.get(state, record_key);
    const root = std.fs.path.dirname(std.fs.path.dirname(path).?).?;
    const rel = if (std.mem.eql(u8, version_key, "version")) "current/rill-runtime" else "rollback/rill-runtime";
    if (!verifiedManagedFile(root, rel, record)) return null;
    var info = util.objAlloc(alloc);
    try util.putStr(&info, "version", version);
    if (util.getStr(state, artifact_key)) |artifact_id| try util.putStr(&info, "artifactId", artifact_id) else try util.put(&info, "artifactId", .null);
    try util.putStr(&info, "path", path);
    if (include_probe) {
        if (util.get(state, "activatedAtEpochSeconds")) |activated|
            try util.put(&info, "activatedAtEpochSeconds", activated);
        if (util.get(state, "probe")) |probe|
            try util.put(&info, "probe", try util.clone(alloc, probe));
    }
    return info;
}

const Status = struct {
    value: Value,
    available: bool,
    current_version: ?[]const u8,
};

fn statusLocked(alloc: Allocator, paths: Paths, platform: ?Platform, recovery: bool, lock_missing: bool) Error!Status {
    var out = util.objAlloc(alloc);
    try util.putInt(&out, "schemaVersion", 1);
    try util.putStr(&out, "channel", "stable");
    try util.putInt(&out, "requiredApiVersion", SUPPORTED_API_VERSION);
    if (platform == null) {
        try util.putBool(&out, "supported", false);
        try util.put(&out, "platform", .null);
        try util.putBool(&out, "available", false);
        try util.putStr(&out, "unavailableReason", "unsupported-platform");
        try util.put(&out, "current", .null);
        try util.put(&out, "rollback", .null);
        return .{ .value = out, .available = false, .current_version = null };
    }
    try util.putBool(&out, "supported", true);
    try util.put(&out, "platform", try platformValue(alloc, platform.?));
    const state = try readState(alloc, paths, false);
    var pending = recovery;
    if (!pending) pending = pendingTransactions(alloc, paths.root) catch true;
    if (lock_missing and state.present) pending = true;
    var current: ?Value = null;
    var rollback: ?Value = null;
    if (!pending) {
        current = try installedInfo(alloc, state.value, "version", "artifactId", "currentRecord", paths.current, true);
        rollback = try installedInfo(alloc, state.value, "rollbackVersion", "rollbackArtifactId", "rollbackRecord", paths.rollback, false);
    }
    const available = current != null;
    try util.putBool(&out, "available", available);
    if (pending) {
        try util.putStr(&out, "unavailableReason", "recovery-required");
    } else if (state.present and util.getStr(state.value, "version") != null and current == null) {
        try util.putStr(&out, "unavailableReason", "unverified-current");
    } else try util.put(&out, "unavailableReason", .null);
    if (current) |c| try util.put(&out, "current", c) else try util.put(&out, "current", .null);
    if (rollback) |r| try util.put(&out, "rollback", r) else try util.put(&out, "rollback", .null);
    return .{
        .value = out,
        .available = available,
        .current_version = if (current != null) util.getStr(state.value, "version") else null,
    };
}

pub const ResolvedRelease = struct {
    index: VerifiedIndex,
    artifact: Value,
    expected: []const u8,
};

fn resolveVerified(alloc: Allocator, platform: Platform) !ResolvedRelease {
    const bytes = try fetchIndexAlloc(alloc);
    defer alloc.free(bytes);
    var index = try verifyIndexBytes(alloc, bytes, "stable");
    errdefer index.parsed.deinit();
    const artifact = try selectRuntime(index.payload, platform, SUPPORTED_API_VERSION);
    const expected = testHooks().expected_release;
    const selected = util.getStr(artifact, "version") orelse return error.ValidationFailed;
    if (!std.mem.eql(u8, selected, expected)) return error.ValidationFailed;
    return .{ .index = index, .artifact = artifact, .expected = expected };
}

fn resolveCommand(alloc: Allocator, platform: Platform) !Value {
    var resolved = try resolveVerified(alloc, platform);
    defer resolved.index.parsed.deinit();
    var out = util.objAlloc(alloc);
    try util.put(&out, "platform", try platformValue(alloc, platform));
    try util.putStr(&out, "indexUrl", testHooks().index_url);
    try util.putStr(&out, "channel", util.getStr(resolved.index.payload, "channel").?);
    try util.putStr(&out, "publisherKeyId", util.getStr(resolved.index.payload, "publisherKeyId").?);
    try util.putStr(&out, "version", util.getStr(resolved.artifact, "version").?);
    try util.put(&out, "artifact", try util.clone(alloc, resolved.artifact));
    try util.put(&out, "payload", try util.clone(alloc, resolved.index.payload));
    try util.putStr(&out, "expectedReleaseVersion", resolved.expected);
    try util.putStr(&out, "selectedReleaseVersion", util.getStr(resolved.artifact, "version").?);
    return out;
}

fn writeActivatedState(paths: Paths, prior: State, previous_good: bool, artifact: Value, probe: Value, resolved: ResolvedRelease, platform: Platform) !Value {
    _ = paths;
    var state = if (prior.present) prior.value else util.objAlloc(util.scratch());
    if (previous_good) {
        const old_version = util.getStr(state, "version").?;
        const old_artifact = util.getStr(state, "artifactId");
        const old_record = util.get(state, "currentRecord");
        try util.putStr(&state, "rollbackVersion", old_version);
        if (old_artifact) |a| try util.putStr(&state, "rollbackArtifactId", a) else try util.put(&state, "rollbackArtifactId", .null);
        if (old_record) |r| try util.put(&state, "rollbackRecord", r) else try util.put(&state, "rollbackRecord", .null);
    }
    var record = util.objAlloc(util.scratch());
    try util.putStr(&record, "sha256", util.getStr(artifact, "sha256").?);
    try util.putInt(&record, "size", util.getInt(artifact, "size").?);
    try util.putStr(&record, "indexSha256", &resolved.index.index_sha256);
    if (util.getStr(resolved.index.payload, "publisherKeyId")) |kid| try util.putStr(&record, "publisherKeyId", kid) else try util.put(&record, "publisherKeyId", .null);
    try util.putStr(&record, "version", util.getStr(artifact, "version").?);
    try util.put(&record, "platform", try platformValue(util.scratch(), platform));
    try util.putInt(&record, "runtimeApiVersion", util.getInt(artifact, "runtimeApiVersion").?);
    try util.putStr(&record, "artifactId", util.getStr(artifact, "id").?);
    try util.put(&record, "probe", probe);

    try util.putStr(&state, "version", util.getStr(artifact, "version").?);
    try util.putStr(&state, "artifactId", util.getStr(artifact, "id").?);
    try util.putStr(&state, "targetOs", util.getStr(artifact, "targetOs").?);
    try util.putStr(&state, "targetArch", util.getStr(artifact, "targetArch").?);
    if (util.getStr(artifact, "targetLibc")) |libc| try util.putStr(&state, "targetLibc", libc) else try util.put(&state, "targetLibc", .null);
    try util.putInt(&state, "runtimeApiVersion", util.getInt(artifact, "runtimeApiVersion").?);
    try util.putStr(&state, "source", "rill-ml-stable-index");
    try util.putInt(&state, "activatedAtEpochSeconds", util.nowSeconds());
    try util.put(&state, "probe", probe);
    try util.put(&state, "currentRecord", record);
    return state;
}

fn activate(alloc: Allocator, paths: Paths, artifact: Value, staged: []const u8, probe: Value, resolved: ResolvedRelease, platform: Platform, previous_good: bool) Error!void {
    var txn = try Transaction.begin(alloc, paths);
    errdefer txn.rollback();
    crashAt("after-snapshots");
    for ([_][]const u8{ paths.current_dir, paths.rollback_dir }) |dir| {
        const st = fs.statNoFollow(dir) catch |err| switch (err) {
            error.FileNotFound => null,
            else => return error.UnsafePath,
        };
        if (st) |s| if (!linux.S.ISDIR(s.mode)) return error.UnsafePath;
    }
    const prior = try readState(alloc, paths, true);
    if (previous_good) {
        fs.mkdirp(paths.rollback_dir) catch return error.RecoveryRequired;
        try rejectAncestorSymlinks(paths.rollback_dir);
        fs.unlinkStrict(paths.rollback) catch return error.RecoveryRequired;
        fs.rename(paths.current, paths.rollback) catch return error.RecoveryRequired;
    }
    fs.mkdirp(paths.current_dir) catch return error.RecoveryRequired;
    try rejectAncestorSymlinks(paths.current_dir);
    fs.rename(staged, paths.current) catch return error.RecoveryRequired;
    fsyncIfDir(paths.current_dir);
    fsyncIfDir(paths.rollback_dir);
    crashAt("after-current-rename");
    const state = try writeActivatedState(paths, prior, previous_good, artifact, probe, resolved, platform);
    fs.writeJson(alloc, paths.state, state, 0o640) catch return error.RecoveryRequired;
    fsyncIfDir(paths.root);
    ensureGroupReadable(paths);
    try txn.commit();
}

fn installResolved(alloc: Allocator, paths: Paths, platform: Platform, probe_kind: []const u8, resolved: ResolvedRelease, prior: State) Error!Value {
    const previous_good = verifiedManagedFile(paths.root, "current/rill-runtime", util.get(prior.value, "currentRecord")) and
        util.getStr(prior.value, "version") != null;
    const staged = try downloadArtifact(alloc, resolved.artifact, paths.staging_dir);
    var model_path: ?[]const u8 = null;
    var handler_path: ?[]const u8 = null;
    var model_version: ?[]const u8 = null;
    var handler_version: ?[]const u8 = null;
    if (std.mem.eql(u8, probe_kind, "handshake")) {
        const packs = try selectHandshakePacks(resolved.index.payload, resolved.artifact);
        model_version = util.getStr(packs.model, "version");
        handler_version = util.getStr(packs.handler, "version");
        model_path = try downloadArtifact(alloc, packs.model, paths.staging_dir);
        handler_path = try downloadArtifact(alloc, packs.handler, paths.staging_dir);
    }
    const probe = try probeRuntime(alloc, staged, .{
        .expected_version = util.getStr(resolved.artifact, "version"),
        .expected_model_version = model_version,
        .expected_handler_version = handler_version,
        .model_path = model_path,
        .handler_path = handler_path,
        .trust_key_id = resolved.index.publisher_key_id,
        .trust_public_key = resolved.index.publisher_public_key,
    });
    try activate(alloc, paths, resolved.artifact, staged, probe, resolved, platform, previous_good);
    const status = try statusLocked(alloc, paths, platform, false, false);
    var out = util.objAlloc(alloc);
    try util.putBool(&out, "activated", true);
    try util.put(&out, "status", status.value);
    try util.put(&out, "probe", probe);
    return out;
}

fn installLocked(alloc: Allocator, paths: Paths, platform: Platform, probe_kind: []const u8, allow_downgrade: bool, guard_state_version: bool) Error!Value {
    var resolved = try resolveVerified(alloc, platform);
    defer resolved.index.parsed.deinit();
    const prior = try readState(alloc, paths, true);
    const current_verified = verifiedManagedFile(paths.root, "current/rill-runtime", util.get(prior.value, "currentRecord")) and
        util.getStr(prior.value, "version") != null;
    if (guard_state_version and current_verified) {
        if (util.getStr(prior.value, "version")) |current| {
            const selected = util.getStr(resolved.artifact, "version").?;
            if ((try compareSemver(selected, current)) == .lt and !allow_downgrade)
                return error.DowngradeRefused;
        }
    }
    return installResolved(alloc, paths, platform, probe_kind, resolved, prior);
}

fn rollbackLocked(alloc: Allocator, paths: Paths, platform: Platform) Error!Value {
    const state = try readState(alloc, paths, true);
    if (!verifiedManagedFile(paths.root, "rollback/rill-runtime", util.get(state.value, "rollbackRecord")))
        return error.NoRollback;
    var txn = try Transaction.begin(alloc, paths);
    errdefer txn.rollback();
    fs.unlinkStrict(paths.current) catch return error.RecoveryRequired;
    fs.mkdirp(paths.current_dir) catch return error.RecoveryRequired;
    fs.rename(paths.rollback, paths.current) catch return error.RecoveryRequired;
    var next = state.value;
    const old_version = util.getStr(next, "version");
    const old_artifact = util.getStr(next, "artifactId");
    const old_record = util.get(next, "currentRecord");
    const rollback_version = util.getStr(next, "rollbackVersion") orelse return error.StateInvalid;
    const rollback_artifact = util.getStr(next, "rollbackArtifactId");
    const rollback_record = util.get(next, "rollbackRecord");
    if (old_version) |v| try util.putStr(&next, "rollbackVersion", v) else try util.put(&next, "rollbackVersion", .null);
    if (old_artifact) |a| try util.putStr(&next, "rollbackArtifactId", a) else try util.put(&next, "rollbackArtifactId", .null);
    if (old_record) |r| try util.put(&next, "rollbackRecord", r) else try util.put(&next, "rollbackRecord", .null);
    try util.putStr(&next, "version", rollback_version);
    if (rollback_artifact) |a| try util.putStr(&next, "artifactId", a) else try util.put(&next, "artifactId", .null);
    if (rollback_record) |r| try util.put(&next, "currentRecord", r) else try util.put(&next, "currentRecord", .null);
    fs.writeJson(alloc, paths.state, next, 0o640) catch return error.RecoveryRequired;
    ensureGroupReadable(paths);
    try txn.commit();
    const status = try statusLocked(alloc, paths, platform, false, false);
    var out = util.objAlloc(alloc);
    try util.putBool(&out, "rolledBack", true);
    try util.put(&out, "status", status.value);
    return out;
}

pub fn dispatchCli(alloc: Allocator, rillml_root: []const u8, args: []const []const u8) !Value {
    const previous_scratch = util.setScratch(alloc);
    defer _ = util.setScratch(previous_scratch);
    return dispatchCliWithScratch(alloc, rillml_root, args);
}

fn dispatchCliWithScratch(alloc: Allocator, rillml_root: []const u8, args: []const []const u8) !Value {
    if (builtin.os.tag != .linux) return error.UnsupportedPlatform;
    if (linux.geteuid() != 0 and !testHooks().allow_nonroot) return error.RootRequired;
    if (args.len == 0) return error.BadUsage;
    const command = args[0];
    const takes_probe = std.mem.eql(u8, command, "install") or
        std.mem.eql(u8, command, "upgrade") or std.mem.eql(u8, command, "reinstall");
    const takes_downgrade = std.mem.eql(u8, command, "install") or
        std.mem.eql(u8, command, "upgrade") or std.mem.eql(u8, command, "reinstall");
    var probe_kind: []const u8 = "lightweight";
    var allow_downgrade = false;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        if (takes_probe and std.mem.eql(u8, args[i], "--probe")) {
            i += 1;
            if (i >= args.len) return error.BadUsage;
            probe_kind = args[i];
        } else if (takes_downgrade and std.mem.eql(u8, args[i], "--allow-downgrade")) {
            allow_downgrade = true;
        } else return error.BadUsage;
    }
    if (!std.mem.eql(u8, probe_kind, "lightweight") and !std.mem.eql(u8, probe_kind, "handshake"))
        return error.BadUsage;
    const known_command = eqlAny(command, &.{ "status", "resolve", "install", "upgrade", "reinstall", "rollback" });
    if (!known_command) return error.BadUsage;
    const paths = try Paths.init(alloc, rillml_root);
    const wants_status = std.mem.eql(u8, command, "status");
    if (std.mem.eql(u8, command, "resolve")) {
        const platform = try detectPlatform();
        return resolveCommand(alloc, platform);
    }
    const lock = LifecycleLock.acquire(paths, wants_status, !wants_status) catch |err| {
        if (wants_status) {
            const platform = detectPlatform() catch null;
            var out = util.objAlloc(alloc);
            try util.putInt(&out, "schemaVersion", 1);
            try util.putStr(&out, "channel", "stable");
            try util.putInt(&out, "requiredApiVersion", SUPPORTED_API_VERSION);
            try util.putBool(&out, "supported", platform != null);
            if (platform) |p| try util.put(&out, "platform", try platformValue(alloc, p)) else try util.put(&out, "platform", .null);
            try util.putBool(&out, "available", false);
            try util.putStr(&out, "unavailableReason", "recovery-required");
            try util.put(&out, "current", .null);
            try util.put(&out, "rollback", .null);
            return out;
        }
        return err;
    };
    var maybe_lock = lock;
    defer if (maybe_lock) |*l| l.release();
    const lock_missing = maybe_lock == null;
    const platform = detectPlatform() catch |err| switch (err) {
        error.UnsupportedPlatform => if (wants_status) null else return error.UnsupportedPlatform,
        else => return err,
    };
    if (wants_status) return (try statusLocked(alloc, paths, platform, false, lock_missing)).value;
    try recoverTransactions(alloc, paths);
    if (std.mem.eql(u8, command, "install"))
        return installLocked(alloc, paths, platform.?, probe_kind, allow_downgrade, true);
    if (std.mem.eql(u8, command, "upgrade")) {
        // Resolve once for both comparison and possible installation.
        var resolved = try resolveVerified(alloc, platform.?);
        defer resolved.index.parsed.deinit();
        const prior = try readState(alloc, paths, true);
        const current_verified = verifiedManagedFile(paths.root, "current/rill-runtime", util.get(prior.value, "currentRecord")) and
            util.getStr(prior.value, "version") != null;
        if (current_verified) {
            if (util.getStr(prior.value, "version")) |current| {
                const selected = util.getStr(resolved.artifact, "version").?;
                const ordering = try compareSemver(selected, current);
                if (ordering == .lt and !allow_downgrade) return error.DowngradeRefused;
                if (ordering == .eq) {
                    const status = try statusLocked(alloc, paths, platform.?, false, false);
                    var out = util.objAlloc(alloc);
                    try util.putBool(&out, "upgraded", false);
                    try util.putStr(&out, "reason", "already-current");
                    try util.put(&out, "status", status.value);
                    return out;
                }
            }
        }
        // The signed fetch and installation use this same resolved snapshot.
        return installResolved(alloc, paths, platform.?, probe_kind, resolved, prior);
    }
    if (std.mem.eql(u8, command, "reinstall")) {
        const status = try statusLocked(alloc, paths, platform.?, false, false);
        if (status.available) {
            var out = util.objAlloc(alloc);
            try util.putBool(&out, "reused", true);
            try util.put(&out, "status", status.value);
            return out;
        }
        return installLocked(alloc, paths, platform.?, probe_kind, false, false);
    }
    if (std.mem.eql(u8, command, "rollback")) return rollbackLocked(alloc, paths, platform.?);
    return error.BadUsage;
}

// ------------------------------------------------------------------- tests

const testing = std.testing;

test "production trust table binds both rotation keys" {
    try testing.expectEqualStrings(
        "29fd1fc2f22bd7e405aec167ff0a0d8de791f011c415075d4c5f9f64fd93fc2e",
        trustedPublisherKey(DEFAULT_PUBLISHER_KEY_ID).?,
    );
    try testing.expectEqualStrings(
        "20ca447b4659b7f7fd8ae1eb3f74f4f6320c51b6c192857d6c54d921186eaf31",
        trustedPublisherKey(ROTATED_PUBLISHER_KEY_ID).?,
    );
    try testing.expect(trustedPublisherKey("rillml-examples-2025-000") == null);
}

test "production build exposes no fixture trust override" {
    // zig build test compiles without -Drillml-test-hooks, which is exactly
    // the production trust path: nothing ambient can move the anchor.
    try testing.expect(!testHooks().trust_override);
}

test "unknown publisher id fails closed before any signature work" {
    const raw =
        "{\"payload\":{\"schemaVersion\":3,\"publisherKeyId\":\"rillml-examples-2025-000\"," ++
        "\"channel\":\"stable\",\"artifacts\":[{\"kind\":\"runtime\",\"id\":\"rill-runtime\"," ++
        "\"version\":\"1.5.3\",\"url\":\"https://example.invalid/rill-runtime\"," ++
        "\"sha256\":\"0000000000000000000000000000000000000000000000000000000000000000\"," ++
        "\"size\":1,\"targetOs\":\"linux\",\"targetArch\":\"x86_64\",\"targetLibc\":\"gnu\"," ++
        "\"runtimeApiVersion\":2}]},\"signature\":\"" ++
        "00000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000\"}";
    try testing.expectError(error.ValidationFailed, verifyIndexBytes(testing.allocator, raw, "stable"));
}

test "rotated publisher id requires the rotated key, not the old one" {
    // A envelope that claims the rotated id while carrying the old key's
    // signature shape must not pass: the id resolves to exactly one key.
    const raw =
        "{\"payload\":{\"schemaVersion\":3,\"publisherKeyId\":\"rillml-examples-2026-002\"," ++
        "\"channel\":\"stable\",\"artifacts\":[{\"kind\":\"runtime\",\"id\":\"rill-runtime\"," ++
        "\"version\":\"1.5.3\",\"url\":\"https://example.invalid/rill-runtime\"," ++
        "\"sha256\":\"0000000000000000000000000000000000000000000000000000000000000000\"," ++
        "\"size\":1,\"targetOs\":\"linux\",\"targetArch\":\"x86_64\",\"targetLibc\":\"gnu\"," ++
        "\"runtimeApiVersion\":2}]},\"signature\":\"" ++
        "00000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000\"}";
    try testing.expectError(error.ValidationFailed, verifyIndexBytes(testing.allocator, raw, "stable"));
    try testing.expectEqualStrings(
        ROTATED_PUBLIC_KEY_HEX,
        trustedPublisherKey(ROTATED_PUBLISHER_KEY_ID).?,
    );
    try testing.expect(!std.mem.eql(u8, ROTATED_PUBLIC_KEY_HEX, DEFAULT_PUBLIC_KEY_HEX));
}
