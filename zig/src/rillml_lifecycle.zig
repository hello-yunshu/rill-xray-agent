//! Root-side RillML lifecycle manager (native Zig port).
//!
//! Authoritative reference: `python/rill_xray_agent/rillml_artifact.py` (asset
//! consumption / staging / activation) plus `rillml_ed25519.py` (signature
//! verification) and `cli.py::_rillml_dispatch` (command surface). The JSON
//! documents, status layout, empty/`null` field placement, failure codes and
//! messages are kept byte-compatible with that implementation so the Runtime
//! (`rillml.zig`, read-only) and the operator CLI see the same contract.
//!
//! Invariants preserved from the reference:
//!
//!   * only the pinned `https://` stable index is consumed, and only after its
//!     Ed25519 envelope signature verified over the canonical payload bytes;
//!   * platform selection is fail-closed (Linux x86_64/aarch64/armv7 and an
//!     explicitly identified glibc/musl ABI; never a guess);
//!   * downloads are bounded (scheme, redirect hops, byte cap, attempts,
//!     wall-clock deadline), re-verified by size + SHA-256, and only ever land
//!     in `staging/` before an atomic promotion;
//!   * every mutation happens under `.lifecycle.lock` (LOCK_EX) and inside a
//!     `.txn-*` state transaction whose journal allows crash recovery;
//!   * nothing is written outside the configured root; archive members are
//!     whitelisted (no absolute paths, no `..`, no links/devices, no duplicate
//!     normalized members);
//!   * a failed download, verification or probe never replaces `current/`.
//!
//! ## HTTPS transport
//!
//! Downloads use the system `curl` through `proc.zig` (argv vector, fixed PATH,
//! bounded output, hard deadline, no shell), not `std.http.Client`:
//!
//!   * `std.http.Client` requires a `std.Io` instance for every TCP/TLS
//!     operation, and the CLI entrypoint (`main_cli.zig`, which this port must
//!     not modify) never installs one before calling `dispatch`;
//!   * production egress needs the system TLS trust store and, on proxied
//!     hosts, an `HTTPS_PROXY`; curl supplies the former natively and only the
//!     proxy variables are forwarded explicitly (proc.zig runs the child with a
//!     fixed environment, so nothing else can leak into it);
//!   * the reference implementation likewise relies on the host TLS trust chain
//!     (`urllib`), so curl is an exact behavioural match rather than a new
//!     trust decision.
//!
//! `setIo` is still provided so a future entrypoint can install the process Io;
//! the transport deliberately stays on the audited curl path (`--proto =https
//! --proto-redir =https` is enforced on this side of the boundary, and the
//! effective URL reported by curl is re-validated after the transfer).
const std = @import("std");
const util = @import("util.zig");
const fs = @import("fsutil.zig");
const proc = @import("proc.zig");
const rillml_state = @import("rillml.zig");
const linux = std.os.linux;

const Allocator = std.mem.Allocator;
const Value = util.Value;

// ------------------------------------------------------- upstream contract

/// Frozen audited release tag; the mutable promotion pointer must never be
/// followed here (it would move consumers off the version pinned in
/// PROVENANCE).
pub const STABLE_INDEX_URL = "https://github.com/hello-yunshu/rill-ml/releases/download/v1.5.3/stable-index.json";
pub const CANDIDATE_INDEX_URL = "https://github.com/hello-yunshu/rill-ml/releases/download/local-ai-candidate/candidate-index.json";
pub const DEFAULT_PUBLISHER_KEY_ID = "rillml-examples-2026-001";
pub const DEFAULT_PUBLIC_KEY_HEX = "29fd1fc2f22bd7e405aec167ff0a0d8de791f011c415075d4c5f9f64fd93fc2e";
pub const INDEX_SCHEMA_VERSION: i64 = 3;
pub const SUPPORTED_API_VERSION: i64 = 2;
pub const RUNTIME_ID_GNU = "rill-runtime";
pub const RUNTIME_ID_MUSL = "rill-runtime-musl";
pub const MODEL_ARTIFACT_ID = "rillml.example.default";
pub const HANDLER_ARTIFACT_ID = "rillml.echo.handler";
pub const RUNTIME_BINARY_NAME = "rill-runtime";

/// Root keeps write ownership; the unprivileged Runtime only reads the tree to
/// reflect it over IPC (same pattern as `root_txn.zig`).
pub const RILL_GROUP = "rill-xray-agent";
pub const ROOT_MODE: u32 = 0o2750;
pub const BIN_MODE: u32 = 0o750;
pub const STATE_MODE: u32 = 0o640;

// --------------------------------------------------------------- bounds

pub const MAX_INDEX_BYTES: u64 = 512 * 1024;
pub const MAX_ARTIFACT_BYTES: u64 = 128 * 1024 * 1024;
pub const MAX_SAFE_INTEGER: i64 = (1 << 53) - 1;
pub const MAX_IPC_LINE_BYTES: usize = 1024 * 1024;
pub const MAX_REDIRECTS: u32 = 5;
pub const DEFAULT_TIMEOUT_MS: u64 = 60_000;
pub const DEFAULT_ATTEMPTS: u32 = 4;
pub const PROBE_TIMEOUT_MS: u64 = 30_000;
pub const LOCK_WAIT_STEP_MS: u64 = 10;
pub const LOCK_WAIT_TIMEOUT_MS: u64 = 2000;
pub const CURL_MAX_OUTPUT: usize = 64 * 1024;

/// Explicitly accepted tar safety bounds (archive members are authenticated by
/// the artifact digest, but their shape is still untrusted).
pub const MAX_TAR_MEMBERS: usize = 1024;
pub const MAX_TAR_TOTAL_BYTES: u64 = 256 * 1024 * 1024;
pub const MAX_TAR_FILE_BYTES: u64 = 128 * 1024 * 1024;

// ---------------------------------------------------------------- contract

pub const Failure = struct { code: []const u8 = "rillmlError", message: []const u8 = "" };

pub const Options = struct { probe: []const u8 = "lightweight", allow_downgrade: bool = false };

/// Process Io, installed by an entrypoint that has one (`std.process.Init.io`).
/// Kept for the HTTPS contract; see the module docs for why the transport is
/// the controlled curl path even when it is present.
var process_io: ?std.Io = null;

pub fn setIo(io: std.Io) void {
    process_io = io;
}

pub fn ioInstalled() bool {
    return process_io != null;
}

/// Failure with a formatted message. The document is truncated to 512 bytes,
/// exactly like `str(exc)[:512]` in the CLI envelope.
fn failf(f: *Failure, comptime fmt: []const u8, args: anytype) error{RillmlFailure} {
    const msg = std.fmt.allocPrint(std.heap.page_allocator, fmt, args) catch fmt;
    f.code = "rillmlError";
    f.message = msg[0..@min(msg.len, 512)];
    return error.RillmlFailure;
}

// ------------------------------------------------------------- primitives

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn startsWith(a: []const u8, b: []const u8) bool {
    return std.mem.startsWith(u8, a, b);
}

fn asciiEqlIgnoreCase(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| {
        if (std.ascii.toLower(x) != std.ascii.toLower(y)) return false;
    }
    return true;
}

fn isIdChar(c: u8) bool {
    return (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or (c >= '0' and c <= '9') or c == '.' or c == '-' or c == '_';
}

fn isLowerHexSha256(s: []const u8) bool {
    if (s.len != 64) return false;
    for (s) |c| {
        if (!((c >= '0' and c <= '9') or (c >= 'a' and c <= 'f'))) return false;
    }
    return true;
}

fn putOptionalStr(obj: *Value, key: []const u8, v: ?[]const u8) !void {
    if (v) |s| try util.putStr(obj, key, s) else try util.put(obj, key, .null);
}

fn putOptionalInt(obj: *Value, key: []const u8, v: ?i64) !void {
    if (v) |n| try util.putInt(obj, key, n) else try util.put(obj, key, .null);
}

fn putOptional(obj: *Value, key: []const u8, v: ?Value) !void {
    if (v) |x| try util.put(obj, key, x) else try util.put(obj, key, .null);
}

/// Strict stable semver `X.Y.Z` (no leading zeros, no pre-release), the Zig
/// equivalent of `STABLE_SEMVER_RE`.
fn semverParse(text: []const u8) ?[3]u64 {
    var parts: [3]u64 = .{ 0, 0, 0 };
    var count: usize = 0;
    var it = std.mem.splitScalar(u8, text, '.');
    while (it.next()) |part| {
        if (count >= 3) return null;
        if (part.len == 0) return null;
        if (part.len > 1 and part[0] == '0') return null;
        for (part) |c| {
            if (c < '0' or c > '9') return null;
        }
        parts[count] = std.fmt.parseInt(u64, part, 10) catch return null;
        count += 1;
    }
    if (count != 3) return null;
    return parts;
}

fn semverLess(a: [3]u64, b: [3]u64) bool {
    for (a, b) |x, y| {
        if (x < y) return true;
        if (x > y) return false;
    }
    return false;
}

fn semverEqual(a: [3]u64, b: [3]u64) bool {
    return !semverLess(a, b) and !semverLess(b, a);
}

// ---------------------------------------------------------------- ed25519

/// RFC 8032 verification through the standard library primitive (no
/// hand-rolled curve arithmetic). Any malformed key/signature is a plain
/// "does not verify", never a crash.
fn ed25519Verify(pub_hex: []const u8, message: []const u8, sig_hex: []const u8) bool {
    if (pub_hex.len != 64 or sig_hex.len != 128) return false;
    var pk_bytes: [32]u8 = undefined;
    _ = std.fmt.hexToBytes(&pk_bytes, pub_hex) catch return false;
    var sig_bytes: [64]u8 = undefined;
    _ = std.fmt.hexToBytes(&sig_bytes, sig_hex) catch return false;
    const public_key = std.crypto.sign.Ed25519.PublicKey.fromBytes(pk_bytes) catch return false;
    const signature = std.crypto.sign.Ed25519.Signature.fromBytes(sig_bytes);
    signature.verify(message, public_key) catch return false;
    return true;
}

// --------------------------------------------------------------- platform

pub const Platform = struct { os: []const u8, arch: []const u8, libc: []const u8 };

const PlatformProbe = struct { platform: ?Platform, reason: ?[]const u8 };

/// Deterministic host identity, failing closed on anything that cannot be
/// positively identified (`detect_platform` in the reference).
fn detectPlatformMaybe(alloc: Allocator) PlatformProbe {
    const detected = rillml_state.detectPlatform();
    if (!eql(detected.os, "linux")) {
        return .{
            .platform = null,
            .reason = std.fmt.allocPrint(alloc, "unsupported OS platform: '{s}'", .{detected.os}) catch "unsupported OS platform",
        };
    }
    if (!eql(detected.arch, "x86_64") and !eql(detected.arch, "aarch64") and !eql(detected.arch, "armv7")) {
        return .{
            .platform = null,
            .reason = std.fmt.allocPrint(alloc, "unsupported CPU architecture: '{s}'", .{detected.arch}) catch "unsupported CPU architecture",
        };
    }
    if (!eql(detected.libc, "gnu") and !eql(detected.libc, "musl")) {
        return .{
            .platform = null,
            .reason = "unable to positively identify Linux libc (glibc vs musl); failing closed rather than guessing an ABI",
        };
    }
    return .{ .platform = .{ .os = detected.os, .arch = detected.arch, .libc = detected.libc }, .reason = null };
}

fn platformValue(alloc: Allocator, platform: Platform) !Value {
    var o = util.objAlloc(alloc);
    try util.putStr(&o, "os", platform.os);
    try util.putStr(&o, "arch", platform.arch);
    try util.putStr(&o, "libc", platform.libc);
    return o;
}

fn runtimeArtifactId(libc: []const u8) []const u8 {
    return if (eql(libc, "musl")) RUNTIME_ID_MUSL else RUNTIME_ID_GNU;
}

// -------------------------------------------------------------- url policy

fn hostOfAuthority(authority: []const u8) []const u8 {
    if (authority.len > 0 and authority[0] == '[') {
        const close = std.mem.indexOfScalar(u8, authority, ']') orelse return "";
        return std.mem.trim(u8, authority[1..close], "[]");
    }
    if (std.mem.indexOfScalar(u8, authority, ':')) |idx| return authority[0..idx];
    return authority;
}

fn isLoopbackHost(host: []const u8) bool {
    return asciiEqlIgnoreCase(host, "localhost") or eql(host, "127.0.0.1") or
        eql(host, "::1") or eql(host, "0.0.0.0") or eql(host, "::");
}

/// Strict HTTPS-only URL policy for everything fetched from the index:
/// no forbidden scheme, no credentials, no fragment, no loopback target.
fn validateHttpsUrl(url: []const u8, fail: *Failure) !void {
    if (url.len == 0) return failf(fail, "artifact URL must be a non-empty string", .{});
    if (std.mem.indexOfScalar(u8, url, '#') != null) {
        return failf(fail, "artifact URL must not contain a fragment: '{s}'", .{url});
    }
    const colon = std.mem.indexOfScalar(u8, url, ':') orelse
        return failf(fail, "artifact URL must use https: '{s}'", .{url});
    const scheme = url[0..colon];
    if (!asciiEqlIgnoreCase(scheme, "https")) {
        const forbidden = [_][]const u8{ "file", "data", "javascript", "ftp", "blob" };
        for (forbidden) |bad| {
            if (asciiEqlIgnoreCase(scheme, bad)) return failf(fail, "forbidden URL scheme: '{s}'", .{url});
        }
        return failf(fail, "artifact URL must use https: '{s}'", .{url});
    }
    const rest = url[colon + 1 ..];
    if (!startsWith(rest, "//")) return failf(fail, "artifact URL must have a host: '{s}'", .{url});
    var authority = rest[2..];
    if (std.mem.indexOfAny(u8, authority, "/?")) |idx| authority = authority[0..idx];
    if (std.mem.indexOfScalar(u8, authority, '@') != null) {
        return failf(fail, "artifact URL must not embed credentials: '{s}'", .{url});
    }
    if (authority.len == 0) return failf(fail, "artifact URL must have a host: '{s}'", .{url});
    const host = hostOfAuthority(authority);
    if (host.len == 0) return failf(fail, "artifact URL must have a host: '{s}'", .{url});
    for (host) |c| {
        if (c == ' ' or c == '\t' or c == '\n' or c == '\r') {
            return failf(fail, "artifact URL must have a host: '{s}'", .{url});
        }
    }
    if (isLoopbackHost(host)) return failf(fail, "artifact URL must not point at localhost: '{s}'", .{url});
}

// --------------------------------------------------------- release index

fn validateArtifactShape(artifact: Value, fail: *Failure) !void {
    if (!util.isObj(artifact)) return failf(fail, "artifact entry must be an object", .{});
    const kind = util.getStr(artifact, "kind") orelse return failf(fail, "unknown artifact kind null", .{});
    if (!eql(kind, "runtime") and !eql(kind, "model") and !eql(kind, "handler") and !eql(kind, "pm-adapter")) {
        return failf(fail, "unknown artifact kind '{s}'", .{kind});
    }
    const common = [_][]const u8{ "kind", "id", "version", "url", "sha256" };
    for (common) |key| {
        const value = util.getStr(artifact, key) orelse "";
        if (value.len == 0) return failf(fail, "artifact missing/invalid field '{s}'", .{key});
    }
    if (!isLowerHexSha256(util.getStr(artifact, "sha256").?)) {
        return failf(fail, "artifact sha256 must be 64 lowercase hex chars", .{});
    }
    const version = util.getStr(artifact, "version").?;
    if (semverParse(version) == null) {
        return failf(fail, "artifact version must be stable X.Y.Z: '{s}'", .{version});
    }
    const size = util.getInt(artifact, "size") orelse
        return failf(fail, "artifact size must be a non-negative safe integer", .{});
    if (size < 0 or size > MAX_SAFE_INTEGER) {
        return failf(fail, "artifact size must be a non-negative safe integer", .{});
    }
    try validateHttpsUrl(util.getStr(artifact, "url").?, fail);
    if (eql(kind, "runtime") or eql(kind, "pm-adapter")) {
        const bound = [_][]const u8{ "targetOs", "targetArch" };
        for (bound) |key| {
            const value = util.getStr(artifact, key) orelse "";
            if (value.len == 0) return failf(fail, "{s} artifact missing/invalid field '{s}'", .{ kind, key });
        }
        if (eql(util.getStr(artifact, "targetOs").?, "linux")) {
            const libc = util.getStr(artifact, "targetLibc") orelse "";
            if (!eql(libc, "gnu") and !eql(libc, "musl")) {
                return failf(fail, "linux {s} artifact missing/invalid targetLibc (gnu|musl)", .{kind});
            }
        }
        if (eql(kind, "pm-adapter")) {
            if (util.getInt(artifact, "pmAdapterProtocolVersion") == null) {
                return failf(fail, "pm-adapter artifact pmAdapterProtocolVersion must be an integer", .{});
            }
        } else if (util.getInt(artifact, "runtimeApiVersion") == null) {
            return failf(fail, "runtime artifact runtimeApiVersion must be an integer", .{});
        }
    } else if (eql(kind, "model")) {
        if (util.getInt(artifact, "runtimeApiVersion") == null) {
            return failf(fail, "model artifact runtimeApiVersion must be an integer", .{});
        }
    } else {
        if (util.getInt(artifact, "runtimeApiVersion") == null) {
            return failf(fail, "handler artifact runtimeApiVersion must be an integer", .{});
        }
        if (util.getInt(artifact, "handlerApiVersion") == null) {
            return failf(fail, "handler artifact handlerApiVersion must be an integer", .{});
        }
        const min_runtime = util.getStr(artifact, "minRuntimeVersion") orelse "";
        if (min_runtime.len == 0) {
            return failf(fail, "handler artifact missing/invalid minRuntimeVersion", .{});
        }
    }
}

/// Verify the signed envelope and return the authenticated payload. The
/// signature covers the canonical payload bytes (sorted keys, compact), which
/// is what the upstream signer commits to.
pub fn parseReleaseIndex(
    alloc: Allocator,
    text: []const u8,
    key_id: []const u8,
    pub_hex: []const u8,
    channel: []const u8,
    fail: *Failure,
) !Value {
    const parsed = util.parse(alloc, text) catch
        return failf(fail, "release index is not valid JSON", .{});
    const envelope = parsed.value;
    if (!util.isObj(envelope)) return failf(fail, "release index envelope must be an object", .{});
    const payload = util.get(envelope, "payload") orelse
        return failf(fail, "release index payload missing or invalid", .{});
    if (!util.isObj(payload)) return failf(fail, "release index payload missing or invalid", .{});
    const signature = util.getStr(envelope, "signature") orelse
        return failf(fail, "release index signature missing or invalid", .{});
    const canonical = try util.canonicalAlloc(alloc, payload);
    if (!ed25519Verify(pub_hex, canonical, signature)) {
        return failf(fail, "release index Ed25519 signature verification failed", .{});
    }
    const schema = util.getInt(payload, "schemaVersion") orelse
        return failf(fail, "release index schemaVersion null not in supported schemas [3]", .{});
    if (schema != INDEX_SCHEMA_VERSION) {
        return failf(fail, "release index schemaVersion {d} not in supported schemas [3]", .{schema});
    }
    const publisher = util.getStr(payload, "publisherKeyId") orelse "";
    if (!eql(publisher, key_id)) {
        return failf(fail, "release index publisherKeyId '{s}' != trusted '{s}'", .{ publisher, key_id });
    }
    if (channel.len > 0) {
        const got = util.getStr(payload, "channel") orelse "";
        if (!eql(got, channel)) {
            return failf(fail, "release index channel '{s}' != required '{s}'", .{ got, channel });
        }
    }
    const artifacts = util.get(payload, "artifacts") orelse
        return failf(fail, "release index has no artifacts", .{});
    if (!util.isArr(artifacts) or artifacts.array.items.len == 0) {
        return failf(fail, "release index has no artifacts", .{});
    }
    for (artifacts.array.items) |artifact| try validateArtifactShape(artifact, fail);
    return payload;
}

fn rejectedReasons(alloc: Allocator, reasons: []const []const u8) []const u8 {
    var out = std.array_list.Managed(u8).init(alloc);
    out.append('[') catch return "[]";
    const limit = @min(reasons.len, 8);
    for (reasons[0..limit], 0..) |reason, idx| {
        if (idx != 0) out.appendSlice(", ") catch {};
        out.append('\'') catch {};
        out.appendSlice(reason) catch {};
        out.append('\'') catch {};
    }
    out.append(']') catch {};
    return out.toOwnedSlice() catch "[]";
}

/// Deterministic single runtime artifact selection: wrong channel, OS, arch,
/// libc/ABI or API incompatible candidates are rejected with a reason, and an
/// ambiguous match is an error rather than an arbitrary pick.
pub fn selectRuntimeArtifact(
    alloc: Allocator,
    payload: Value,
    target_os: []const u8,
    target_arch: []const u8,
    libc: []const u8,
    api_version: i64,
    channel: []const u8,
    fail: *Failure,
) !Value {
    if (channel.len > 0) {
        const got = util.getStr(payload, "channel") orelse "";
        if (!eql(got, channel)) return failf(fail, "release channel '{s}' != required '{s}'", .{ got, channel });
    }
    const wanted_id = runtimeArtifactId(libc);
    var matches = std.array_list.Managed(Value).init(alloc);
    var reasons = std.array_list.Managed([]const u8).init(alloc);
    defer reasons.deinit();
    const artifacts = util.get(payload, "artifacts") orelse util.arrAlloc(alloc);
    if (util.isArr(artifacts)) {
        for (artifacts.array.items) |artifact| {
            if (!eql(util.getStr(artifact, "kind") orelse "", "runtime")) continue;
            if (!eql(util.getStr(artifact, "targetOs") orelse "", target_os)) {
                try reasons.append(try std.fmt.allocPrint(alloc, "os={s}", .{util.getStr(artifact, "targetOs") orelse "null"}));
                continue;
            }
            if (!eql(util.getStr(artifact, "targetArch") orelse "", target_arch)) {
                try reasons.append(try std.fmt.allocPrint(alloc, "arch={s}", .{util.getStr(artifact, "targetArch") orelse "null"}));
                continue;
            }
            if (eql(util.getStr(artifact, "targetOs") orelse "", "linux") and
                !eql(util.getStr(artifact, "targetLibc") orelse "", libc))
            {
                try reasons.append(try std.fmt.allocPrint(alloc, "libc={s}", .{util.getStr(artifact, "targetLibc") orelse "null"}));
                continue;
            }
            if (!eql(util.getStr(artifact, "id") orelse "", wanted_id)) {
                try reasons.append(try std.fmt.allocPrint(alloc, "libc/ABI={s}", .{util.getStr(artifact, "id") orelse "null"}));
                continue;
            }
            const api = util.getInt(artifact, "runtimeApiVersion");
            if (api == null or api.? != api_version) {
                try reasons.append(try std.fmt.allocPrint(alloc, "runtimeApiVersion={d}", .{api orelse 0}));
                continue;
            }
            try matches.append(artifact);
        }
    }
    if (matches.items.len == 1) return matches.items[0];
    if (matches.items.len > 1) return failf(fail, "ambiguous runtime artifact match (n={d})", .{matches.items.len});
    return failf(
        fail,
        "no supported prebuilt rill-runtime for os={s} arch={s} libc={s} apiVersion={d}; rejected candidates: {s}",
        .{ target_os, target_arch, libc, api_version, rejectedReasons(alloc, reasons.items) },
    );
}

pub fn selectNamedArtifact(
    alloc: Allocator,
    payload: Value,
    kind: []const u8,
    artifact_id: []const u8,
    version: ?[]const u8,
    fail: *Failure,
) !Value {
    var found: ?Value = null;
    var count: usize = 0;
    const artifacts = util.get(payload, "artifacts") orelse util.arrAlloc(alloc);
    if (util.isArr(artifacts)) {
        for (artifacts.array.items) |artifact| {
            if (!eql(util.getStr(artifact, "kind") orelse "", kind)) continue;
            if (!eql(util.getStr(artifact, "id") orelse "", artifact_id)) continue;
            if (version) |want| {
                if (!eql(util.getStr(artifact, "version") orelse "", want)) continue;
            }
            count += 1;
            found = artifact;
        }
    }
    if (count != 1) {
        return failf(fail, "expected exactly one {s} artifact id='{s}'; found {d}", .{ kind, artifact_id, count });
    }
    return found.?;
}

const RuntimePair = struct { model: Value, handler: Value };

/// Model/handler compatibility matrix for the v2 IPC handshake probe.
pub fn selectCompatibleModelAndHandler(
    alloc: Allocator,
    payload: Value,
    runtime_artifact: Value,
    fail: *Failure,
) !RuntimePair {
    const runtime_api = util.getInt(runtime_artifact, "runtimeApiVersion") orelse 0;
    const runtime_version = util.getStr(runtime_artifact, "version") orelse "";
    const model = try selectNamedArtifact(alloc, payload, "model", MODEL_ARTIFACT_ID, null, fail);
    if ((util.getInt(model, "runtimeApiVersion") orelse -1) != runtime_api) {
        return failf(fail, "model runtimeApiVersion is incompatible with selected runtime", .{});
    }
    const handler = try selectNamedArtifact(alloc, payload, "handler", HANDLER_ARTIFACT_ID, null, fail);
    if ((util.getInt(handler, "runtimeApiVersion") orelse -1) != runtime_api) {
        return failf(fail, "handler runtimeApiVersion is incompatible with selected runtime", .{});
    }
    if ((util.getInt(handler, "handlerApiVersion") orelse -1) != 1) {
        return failf(fail, "handler handlerApiVersion must be 1", .{});
    }
    const min_runtime = util.getStr(handler, "minRuntimeVersion") orelse "";
    const min_key = semverParse(min_runtime) orelse
        return failf(fail, "unsupported stable semantic version: '{s}'", .{min_runtime});
    const runtime_key = semverParse(runtime_version) orelse
        return failf(fail, "unsupported stable semantic version: '{s}'", .{runtime_version});
    if (semverLess(runtime_key, min_key)) {
        return failf(fail, "handler minRuntimeVersion exceeds selected runtime version", .{});
    }
    return .{ .model = model, .handler = handler };
}

// ------------------------------------------------------------- transport

const CURL_CANDIDATES = [_][]const u8{
    "/usr/bin/curl", "/bin/curl", "/usr/local/bin/curl", "/usr/local/sbin/curl", "/sbin/curl",
};

fn curlBinary() ?[]const u8 {
    for (CURL_CANDIDATES) |candidate| {
        if (fs.exists(candidate) and fs.isRegularNoFollow(candidate)) return candidate;
    }
    return null;
}

fn firstEnv(names: []const []const u8) ?[]const u8 {
    for (names) |name| {
        if (util.getenv(name)) |value| {
            if (value.len > 0) return value;
        }
    }
    return null;
}

/// TEST-ONLY transport injection point. Production never sets it: every real
/// transfer goes through the controlled curl invocation below. It exists so
/// the signed-index / activation / downgrade / recovery logic can be exercised
/// without network access (the reference tests mock `_http_get` the same way).
const TestHook = struct {
    ctx: *anyopaque,
    fetch: *const fn (ctx: *anyopaque, alloc: Allocator, url: []const u8, dest: []const u8, max_bytes: u64, fail: *Failure) anyerror!void,
};

var test_hook: ?TestHook = null;

/// Download `url` into `dest` over HTTPS only. `dest` must not pre-exist.
fn httpsFetchToFile(
    alloc: Allocator,
    url: []const u8,
    dest: []const u8,
    timeout_ms: u64,
    attempts: u32,
    max_bytes: u64,
    fail: *Failure,
) !void {
    try validateHttpsUrl(url, fail);
    if (test_hook) |hook| return hook.fetch(hook.ctx, alloc, url, dest, max_bytes, fail);
    const curl = curlBinary() orelse
        return failf(fail, "no usable curl binary for the https transport", .{});

    const deadline = util.nowMillis() + @as(i64, @intCast(@max(timeout_ms, 1000)));
    var attempt: u32 = 1;
    var last_message: []const u8 = "fetch failed";
    // proc.run replaces the child environment with a fixed PATH, so the egress
    // proxy has to be handed over explicitly instead of being inherited. Only
    // the proxy variables are forwarded (never credentials from the URL, which
    // validateHttpsUrl already rejects).
    const proxy = firstEnv(&.{ "HTTPS_PROXY", "https_proxy", "ALL_PROXY", "all_proxy" });
    const no_proxy = firstEnv(&.{ "NO_PROXY", "no_proxy" });
    while (attempt <= attempts) : (attempt += 1) {
        const remaining = deadline - util.nowMillis();
        if (remaining <= 0) break;
        const max_time_s = @max(1, @divTrunc(remaining, 1000));
        var argv = std.array_list.Managed([]const u8).init(alloc);
        for ([_][]const u8{
            curl,
            "--fail",
            "--silent",
            "--show-error",
            "--location",
            "--max-redirs",
            "5", // MAX_REDIRECTS
            "--proto",
            "=https",
            "--proto-redir",
            "=https",
        }) |arg| try argv.append(arg);
        if (proxy) |value| {
            try argv.append("--proxy");
            try argv.append(value);
            if (no_proxy) |bypass| {
                try argv.append("--noproxy");
                try argv.append(bypass);
            }
        }
        try argv.append("--max-time");
        try argv.append(try std.fmt.allocPrint(alloc, "{d}", .{max_time_s}));
        try argv.append("--max-filesize");
        try argv.append(try std.fmt.allocPrint(alloc, "{d}", .{max_bytes}));
        for ([_][]const u8{
            "--user-agent",
            "rill-xray-agent/1.0",
            "--output",
            dest,
            "--write-out",
            "\n%{http_code} %{url_effective}\n",
            url,
        }) |arg| try argv.append(arg);
        const budget_ms: u64 = @intCast(@min(remaining, @as(i64, std.math.maxInt(i32) - 1)) + 2000);
        const result = proc.run(alloc, argv.items, budget_ms, CURL_MAX_OUTPUT) catch |err| {
            last_message = try std.fmt.allocPrint(alloc, "fetch failed for '{s}': {s}", .{ url, @errorName(err) });
            continue;
        };
        const outcome = parseCurlOutcome(result.output);
        if (result.code == 0 and outcome.code >= 200 and outcome.code <= 299) {
            // The transfer followed the redirect chain inside curl; re-validate
            // the effective URL here so a downgrade can never be hidden.
            if (outcome.url.len == 0) {
                fs.unlink(dest);
                last_message = try std.fmt.allocPrint(alloc, "fetch failed for '{s}': no effective URL reported", .{url});
                continue;
            }
            validateHttpsUrl(outcome.url, fail) catch {
                fs.unlink(dest);
                return failf(fail, "redirect target must be https: '{s}'", .{outcome.url});
            };
            const st = fs.statTry(dest) catch null;
            if (st == null or !linux.S.ISREG(st.?.mode)) {
                last_message = try std.fmt.allocPrint(alloc, "fetch failed for '{s}': no body written", .{url});
                continue;
            }
            if (st.?.size > max_bytes) {
                fs.unlink(dest);
                return failf(fail, "response too large ({d} > {d} bytes)", .{ st.?.size, max_bytes });
            }
            return;
        }
        fs.unlink(dest);
        if (result.code == 63) {
            return failf(fail, "response too large (> {d} bytes)", .{max_bytes});
        }
        const retryable_status = outcome.code == 0 or outcome.code == 408 or outcome.code == 425 or
            outcome.code == 429 or outcome.code == 500 or outcome.code == 502 or
            outcome.code == 503 or outcome.code == 504;
        last_message = if (outcome.code != 0)
            try std.fmt.allocPrint(alloc, "fetch failed for '{s}': HTTP {d}", .{ url, outcome.code })
        else
            try std.fmt.allocPrint(alloc, "fetch failed for '{s}': curl exit {d}", .{ url, result.code });
        if (!retryable_status and outcome.code != 0) break;
        if (attempt < attempts) {
            const shift: u6 = @intCast(@min(attempt - 1, 3));
            const backoff_ms: u64 = (@as(u64, 1) << shift) * 1000;
            const left = deadline - util.nowMillis();
            if (left > 0) util.sleepMillis(@min(backoff_ms, @as(u64, @intCast(left))));
        }
    }
    return failf(fail, "{s}", .{last_message});
}

const CurlOutcome = struct { code: u32 = 0, url: []const u8 = "" };

/// Parse the `--write-out` line: `%{http_code} %{url_effective}`.
fn parseCurlOutcome(output: []const u8) CurlOutcome {
    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, output, "\r\n"), '\n');
    var last_line: []const u8 = "";
    while (lines.next()) |line| {
        if (line.len > 0) last_line = line;
    }
    if (last_line.len < 4) return .{};
    const code = std.fmt.parseInt(u32, last_line[0..3], 10) catch return .{};
    const rest = std.mem.trim(u8, last_line[3..], " ");
    if (rest.len == 0) return .{ .code = code };
    return .{ .code = code, .url = rest };
}

// --------------------------------------------------------------- archives

const TarEntry = struct {
    name: []const u8,
    is_dir: bool,
    size: u64,
};

fn tarNumber(field: []const u8) ?u64 {
    const text = std.mem.trim(u8, field, " \x00");
    if (text.len == 0) return 0;
    var value: u64 = 0;
    for (text) |c| {
        if (c < '0' or c > '7') return null;
        value = value * 8 + (c - '0');
    }
    return value;
}

fn isZeroBlock(block: []const u8) bool {
    for (block) |b| {
        if (b != 0) return false;
    }
    return true;
}

fn cString(field: []const u8) []const u8 {
    const end = std.mem.indexOfScalar(u8, field, 0) orelse field.len;
    return field[0..end];
}

/// Normalize a member path into a safe relative path: no absolute paths, no
/// `..`, no empty/`.` aliases (they would let a duplicate bypass the
/// whitelist), no control bytes and a conservative character set.
fn safeRelativePath(alloc: Allocator, raw: []const u8) !?[]const u8 {
    if (raw.len == 0) return null;
    if (raw[0] == '/' or raw[0] == '\\') return null;
    var out = std.array_list.Managed(u8).init(alloc);
    var it = std.mem.splitScalar(u8, raw, '/');
    while (it.next()) |part| {
        if (part.len == 0) continue;
        if (eql(part, ".")) continue;
        if (eql(part, "..")) return null;
        for (part) |c| {
            if (!isIdChar(c)) return null;
        }
        if (out.items.len != 0) try out.append('/');
        try out.appendSlice(part);
    }
    if (out.items.len == 0) return null;
    return out.items;
}

fn isTarBytes(bytes: []const u8) bool {
    if (bytes.len < 512) return false;
    if (!eql(bytes[257..262], "ustar")) return false;
    // A real ustar header also carries a matching checksum: this keeps a plain
    // binary that happens to contain "ustar" at that offset from being
    // mistaken for an archive.
    const stored = tarNumber(bytes[148..156]) orelse return false;
    var sum: u64 = 0;
    for (bytes[0..512], 0..) |byte, idx| {
        sum += if (idx >= 148 and idx < 156) @as(u64, ' ') else @as(u64, byte);
    }
    return sum == stored;
}

/// Reject anything that is not a plain, bounded, whitelisted regular file or
/// directory entry. Returns the parsed entries (all validated) or an error.
fn iterateTar(alloc: Allocator, bytes: []const u8, fail: *Failure) ![]TarEntry {
    var entries = std.array_list.Managed(TarEntry).init(alloc);
    var names = std.array_list.Managed([]const u8).init(alloc);
    var offset: usize = 0;
    var total_bytes: u64 = 0;
    while (offset + 512 <= bytes.len) {
        const header = bytes[offset .. offset + 512];
        if (isZeroBlock(header)) break;
        if (!eql(header[257..262], "ustar")) return failf(fail, "archive member header is not ustar", .{});
        // Checksum: signed sum with the checksum field read as eight spaces.
        const stored = tarNumber(header[148..156]) orelse
            return failf(fail, "archive member checksum is malformed", .{});
        var sum: u64 = 0;
        for (header, 0..) |byte, idx| {
            sum += if (idx >= 148 and idx < 156) @as(u64, ' ') else @as(u64, byte);
        }
        if (sum != stored) return failf(fail, "archive member checksum mismatch", .{});
        const typeflag = header[156];
        // PAX/GNU extensions could rewrite a subsequent member path: refuse
        // them outright instead of trying to interpret them.
        if (typeflag == 'x' or typeflag == 'g' or typeflag == 'L' or typeflag == 'K') {
            return failf(fail, "unsupported archive extension member type '{c}'", .{typeflag});
        }
        const name = cString(header[0..100]);
        const prefix = cString(header[345..500]);
        var full = std.array_list.Managed(u8).init(alloc);
        if (prefix.len != 0) {
            try full.appendSlice(prefix);
            try full.append('/');
        }
        try full.appendSlice(name);
        const normalized = (try safeRelativePath(alloc, full.items)) orelse
            return failf(fail, "unsafe archive member path: '{s}'", .{full.items});
        for (names.items) |existing| {
            if (eql(existing, normalized)) return failf(fail, "duplicate archive member: '{s}'", .{normalized});
        }
        try names.append(normalized);
        const size = tarNumber(header[124..136]) orelse
            return failf(fail, "archive member size is malformed", .{});
        if (typeflag == '5') {
            if (size != 0) return failf(fail, "archive directory member carries data", .{});
            try entries.append(.{ .name = normalized, .is_dir = true, .size = 0 });
            offset += 512;
            continue;
        }
        if (typeflag != '0' and typeflag != 0) {
            return failf(fail, "unsupported archive member type '{c}' (only regular files and directories are accepted)", .{if (typeflag == 0) '0' else typeflag});
        }
        if (size > MAX_TAR_FILE_BYTES) return failf(fail, "archive member too large: '{s}'", .{normalized});
        total_bytes += size;
        if (total_bytes > MAX_TAR_TOTAL_BYTES) return failf(fail, "archive expands beyond the accepted budget", .{});
        if (entries.items.len >= MAX_TAR_MEMBERS) return failf(fail, "archive has too many members", .{});
        const data_start = offset + 512;
        if (data_start + @as(usize, @intCast(size)) > bytes.len) {
            return failf(fail, "archive member '{s}' is truncated", .{normalized});
        }
        try entries.append(.{
            .name = normalized,
            .is_dir = false,
            .size = size,
        });
        const padded = (size + 511) / 512 * 512;
        offset = data_start + @as(usize, @intCast(padded));
    }
    return entries.toOwnedSlice();
}

/// Safely extract a verified tar payload into `dest_dir`.
fn extractTarSafe(alloc: Allocator, dest_dir: []const u8, bytes: []const u8, fail: *Failure) ![]TarEntry {
    const entries = try iterateTar(alloc, bytes, fail);
    if (entries.len == 0) return failf(fail, "archive has no usable members", .{});
    for (entries) |entry| {
        if (entry.is_dir) {
            const target = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ dest_dir, entry.name });
            try fs.mkdirp(target);
            fs.chmod(target, ROOT_MODE);
            continue;
        }
        // Locate this member's data again from its own header position.
        const data_offset = try findMemberData(alloc, bytes, entry.name, fail);
        const target = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ dest_dir, entry.name });
        if (fs.isSymlink(target)) return failf(fail, "unsafe archive destination: '{s}'", .{target});
        try fs.mkdirp(fs.dirname(target));
        try fs.writeAtomic(target, bytes[data_offset .. data_offset + @as(usize, @intCast(entry.size))], BIN_MODE);
    }
    return entries;
}

/// Walk the archive again to find the payload offset of `name`. Re-parsing
/// instead of caching offsets keeps the extraction writer trivially bounded.
fn findMemberData(alloc: Allocator, bytes: []const u8, name: []const u8, fail: *Failure) !usize {
    var offset: usize = 0;
    while (offset + 512 <= bytes.len) {
        const header = bytes[offset .. offset + 512];
        if (isZeroBlock(header)) break;
        const raw_name = cString(header[0..100]);
        const prefix = cString(header[345..500]);
        var full = std.array_list.Managed(u8).init(alloc);
        if (prefix.len != 0) {
            try full.appendSlice(prefix);
            try full.append('/');
        }
        try full.appendSlice(raw_name);
        const normalized = (try safeRelativePath(alloc, full.items)) orelse "";
        const size = tarNumber(header[124..136]) orelse 0;
        if (eql(normalized, name)) return offset + 512;
        offset += 512 + @as(usize, @intCast((size + 511) / 512 * 512));
    }
    return failf(fail, "archive member '{s}' vanished during extraction", .{name});
}

// ---------------------------------------------------------- artifact files

fn artifactFileName(alloc: Allocator, url: []const u8, fail: *Failure) ![]const u8 {
    var path_part = url;
    if (std.mem.indexOfScalar(u8, path_part, '?')) |idx| path_part = path_part[0..idx];
    if (std.mem.indexOfScalar(u8, path_part, '#')) |idx| path_part = path_part[0..idx];
    const name_raw = if (std.mem.lastIndexOfScalar(u8, path_part, '/')) |idx| path_part[idx + 1 ..] else path_part;
    const name = std.mem.trimEnd(u8, name_raw, "/");
    if (name.len == 0 or name.len > 128 or eql(name, ".") or eql(name, "..") or name[0] == '.' or
        std.mem.indexOf(u8, name, "..") != null or std.mem.indexOfScalar(u8, name, '\\') != null)
    {
        return failf(fail, "artifact URL has no usable filename: '{s}'", .{url});
    }
    for (name) |c| {
        if (c < 0x20 or c == 0x7f) return failf(fail, "artifact URL has no usable filename: '{s}'", .{url});
    }
    return alloc.dupe(u8, name);
}

/// Every ancestor of `path` must be a real directory. A symlinked ancestor
/// would let `O_NOFOLLOW` on the final component be bypassed entirely.
fn ancestorsAreRealDirs(path: []const u8) bool {
    if (path.len == 0) return false;
    var i: usize = 1;
    while (i <= path.len) : (i += 1) {
        if (i != path.len and path[i] != '/') continue;
        const part = path[0..i];
        const st = (fs.statTry(part) catch return false) orelse continue;
        if (!linux.S.ISDIR(st.mode)) return false;
    }
    return true;
}

fn verifyArtifactFile(artifact: Value, path: []const u8, fail: *Failure) !void {
    const expected_size = util.getInt(artifact, "size") orelse 0;
    const expected_sha = util.getStr(artifact, "sha256") orelse "";
    const st = fs.statNoFollow(path) catch
        return failf(fail, "artifact is not inspectable: '{s}'", .{path});
    if (!linux.S.ISREG(st.mode)) return failf(fail, "artifact is not a regular file: '{s}'", .{path});
    if (st.size != @as(u64, @intCast(expected_size))) {
        return failf(fail, "size mismatch (expected {d}, got {d})", .{ expected_size, st.size });
    }
    const actual = try fs.fileSha256NoFollow(path);
    if (!eql(&actual, expected_sha)) {
        return failf(fail, "SHA-256 mismatch (expected {s}, got {s})", .{ expected_sha, actual });
    }
}

// ------------------------------------------------------------ child IPC

fn setNonBlocking(fd: linux.fd_t) void {
    const flags_rc = linux.fcntl(fd, linux.F.GETFL, 0);
    if (linux.errno(flags_rc) == .SUCCESS) {
        const nonblock: usize = @as(u32, @bitCast(linux.O{ .NONBLOCK = true }));
        _ = linux.fcntl(fd, linux.F.SETFL, flags_rc | nonblock);
    }
}

/// Minimal stdin/stdout/stderr child used by the v2 handshake probe. proc.zig
/// only captures output (no stdin), so the handshake needs its own spawn with
/// the same policy: absolute argv[0], fixed PATH, bounded output, hard kill.
const IpcChild = struct {
    alloc: Allocator,
    pid: linux.pid_t,
    in_fd: linux.fd_t,
    out_fd: linux.fd_t,
    err_fd: linux.fd_t,
    reaped: bool = false,

    fn spawn(alloc: Allocator, argv: []const []const u8, fail: *Failure) !IpcChild {
        if (argv.len == 0 or argv[0].len == 0 or argv[0][0] != '/') {
            return failf(fail, "runtime probe requires an absolute executable path", .{});
        }
        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();
        const a = arena.allocator();
        const zargv = try a.allocSentinel(?[*:0]const u8, argv.len, null);
        for (argv, 0..) |arg, i| {
            const z = try a.allocSentinel(u8, arg.len, 0);
            @memcpy(z[0..arg.len], arg);
            zargv[i] = z.ptr;
        }
        const zpath = try a.allocSentinel(u8, argv[0].len, 0);
        @memcpy(zpath[0..argv[0].len], argv[0]);
        const env_text = try std.fmt.allocPrint(a, "PATH={s}", .{proc.FIXED_PATH});
        const zenv = try a.allocSentinel(u8, env_text.len, 0);
        @memcpy(zenv[0..env_text.len], env_text);
        const zenvp = try a.allocSentinel(?[*:0]const u8, 1, null);
        zenvp[0] = zenv.ptr;

        var in_pipe: [2]linux.fd_t = undefined;
        var out_pipe: [2]linux.fd_t = undefined;
        var err_pipe: [2]linux.fd_t = undefined;
        if (linux.errno(linux.pipe2(&in_pipe, .{ .CLOEXEC = true })) != .SUCCESS) {
            return failf(fail, "runtime probe pipe failed", .{});
        }
        if (linux.errno(linux.pipe2(&out_pipe, .{ .CLOEXEC = true })) != .SUCCESS) {
            _ = linux.close(in_pipe[0]);
            _ = linux.close(in_pipe[1]);
            return failf(fail, "runtime probe pipe failed", .{});
        }
        if (linux.errno(linux.pipe2(&err_pipe, .{ .CLOEXEC = true })) != .SUCCESS) {
            _ = linux.close(in_pipe[0]);
            _ = linux.close(in_pipe[1]);
            _ = linux.close(out_pipe[0]);
            _ = linux.close(out_pipe[1]);
            return failf(fail, "runtime probe pipe failed", .{});
        }
        const pid_rc = linux.syscall2(.clone, @backingInt(linux.SIG.CHLD), 0);
        const pid: linux.pid_t = @intCast(pid_rc);
        switch (linux.errno(pid_rc)) {
            .SUCCESS => {},
            else => {
                for ([_]linux.fd_t{ in_pipe[0], in_pipe[1], out_pipe[0], out_pipe[1], err_pipe[0], err_pipe[1] }) |fd| {
                    _ = linux.close(fd);
                }
                return failf(fail, "failed to execute runtime", .{});
            },
        }
        if (pid == 0) {
            _ = linux.dup2(in_pipe[0], 0);
            _ = linux.dup2(out_pipe[1], 1);
            _ = linux.dup2(err_pipe[1], 2);
            for ([_]linux.fd_t{ in_pipe[0], in_pipe[1], out_pipe[0], out_pipe[1], err_pipe[0], err_pipe[1] }) |fd| {
                if (fd > 2) _ = linux.close(fd);
            }
            _ = linux.execve(zpath.ptr, zargv.ptr, zenvp.ptr);
            linux.exit(127);
        }
        _ = linux.close(in_pipe[0]);
        _ = linux.close(out_pipe[1]);
        _ = linux.close(err_pipe[1]);
        setNonBlocking(in_pipe[1]);
        setNonBlocking(out_pipe[0]);
        setNonBlocking(err_pipe[0]);
        return .{
            .alloc = alloc,
            .pid = pid,
            .in_fd = in_pipe[1],
            .out_fd = out_pipe[0],
            .err_fd = err_pipe[0],
        };
    }

    fn reapIfExited(self: *IpcChild) void {
        if (self.reaped) return;
        var status: i32 = 0;
        const rc = linux.wait4(self.pid, &status, linux.W.NOHANG, null);
        switch (linux.errno(rc)) {
            .SUCCESS => {
                if (rc == @as(usize, @intCast(self.pid))) self.reaped = true;
            },
            .CHILD => self.reaped = true,
            else => {},
        }
    }

    fn writeAll(self: *IpcChild, bytes: []const u8, deadline: i64, fail: *Failure) !void {
        var off: usize = 0;
        while (off < bytes.len) {
            const rc = linux.write(self.in_fd, bytes.ptr + off, bytes.len - off);
            switch (linux.errno(rc)) {
                .SUCCESS => {
                    if (rc == 0) return failf(fail, "runtime IPC write made no progress", .{});
                    off += rc;
                },
                .INTR => continue,
                .AGAIN => {
                    const remaining = deadline - util.nowMillis();
                    if (remaining <= 0) return failf(fail, "runtime IPC deadline expired", .{});
                    var pfd = [_]linux.pollfd{.{ .fd = self.in_fd, .events = linux.POLL.OUT }};
                    _ = linux.poll(&pfd, 1, @intCast(@min(remaining, 250)));
                },
                .PIPE => return failf(fail, "runtime closed IPC input", .{}),
                else => return failf(fail, "runtime IPC write failed", .{}),
            }
        }
    }

    fn drainStderr(self: *IpcChild, sink: *std.array_list.Managed(u8)) void {
        var buf: [4096]u8 = undefined;
        while (true) {
            const rc = linux.read(self.err_fd, &buf, buf.len);
            switch (linux.errno(rc)) {
                .SUCCESS => {
                    if (rc == 0) return;
                    if (sink.items.len < 512) {
                        const take = @min(@as(usize, rc), 512 - sink.items.len);
                        sink.appendSlice(buf[0..take]) catch return;
                    }
                },
                .AGAIN => return,
                else => return,
            }
        }
    }

    fn readLine(self: *IpcChild, alloc: Allocator, deadline: i64, fail: *Failure) ![]const u8 {
        var out = std.array_list.Managed(u8).init(alloc);
        var stderr_prefix = std.array_list.Managed(u8).init(alloc);
        defer stderr_prefix.deinit();
        var buf: [16 * 1024]u8 = undefined;
        while (true) {
            if (std.mem.indexOfScalar(u8, out.items, '\n')) |idx| return out.items[0..idx];
            if (out.items.len > MAX_IPC_LINE_BYTES) {
                return failf(fail, "runtime response exceeds IPC line bound", .{});
            }
            const remaining = deadline - util.nowMillis();
            if (remaining <= 0) return failf(fail, "runtime IPC deadline expired", .{});
            var pfds = [2]linux.pollfd{
                .{ .fd = self.out_fd, .events = linux.POLL.IN },
                .{ .fd = self.err_fd, .events = linux.POLL.IN },
            };
            const rc = linux.poll(&pfds, 2, @intCast(@min(remaining, 250)));
            if (linux.errno(rc) != .SUCCESS or rc == 0) {
                self.reapIfExited();
                continue;
            }
            self.drainStderr(&stderr_prefix);
            if (pfds[0].revents == 0) continue;
            const n = linux.read(self.out_fd, &buf, buf.len);
            switch (linux.errno(n)) {
                .SUCCESS => {
                    if (n == 0) {
                        self.reapIfExited();
                        return failf(fail, "runtime closed stdout; stderr={s}", .{stderr_prefix.items});
                    }
                    try out.appendSlice(buf[0..n]);
                },
                .AGAIN, .INTR => {},
                else => return failf(fail, "runtime IPC read failed", .{}),
            }
        }
    }

    /// One NDJSON request/response round-trip.
    fn call(self: *IpcChild, alloc: Allocator, request: Value, deadline: i64, fail: *Failure) !Value {
        const body = try util.canonicalAlloc(alloc, request);
        const line = try std.fmt.allocPrint(alloc, "{s}\n", .{body});
        try self.writeAll(line, deadline, fail);
        const raw = try self.readLine(alloc, deadline, fail);
        const parsed = util.parse(alloc, raw) catch
            return failf(fail, "runtime returned invalid JSON", .{});
        if (!util.isObj(parsed.value)) return failf(fail, "runtime IPC response must be a JSON object", .{});
        return parsed.value;
    }

    fn close(self: *IpcChild) void {
        _ = linux.kill(self.pid, .KILL);
        if (!self.reaped) {
            var status: i32 = 0;
            const rc = linux.wait4(self.pid, &status, 0, null);
            if (linux.errno(rc) == .SUCCESS) self.reaped = true;
        }
        _ = linux.close(self.in_fd);
        _ = linux.close(self.out_fd);
        _ = linux.close(self.err_fd);
    }
};

/// Startup / compatibility probe of a staged binary. A failure here must never
/// replace `current/`.
fn probeRuntime(
    m: *Manager,
    runtime_path: []const u8,
    expected_version: ?[]const u8,
    expected_model_version: ?[]const u8,
    expected_handler_version: ?[]const u8,
    model_path: ?[]const u8,
    handler_path: ?[]const u8,
) !Value {
    const st = (fs.statTry(runtime_path) catch null) orelse
        return failf(m.fail, "runtime binary missing: {s}", .{runtime_path});
    if (!linux.S.ISREG(st.mode)) return failf(m.fail, "runtime binary missing: {s}", .{runtime_path});
    if (st.mode & 0o111 == 0) return failf(m.fail, "runtime binary is not executable: {s}", .{runtime_path});

    if (model_path != null and handler_path != null) {
        const trust = try std.fmt.allocPrint(m.alloc, "{s}={s}", .{ m.key_id, m.pub_hex });
        var argv = std.array_list.Managed([]const u8).init(m.alloc);
        try argv.append(runtime_path);
        try argv.append("serve");
        try argv.append("--pack");
        try argv.append(model_path.?);
        try argv.append("--model-trust-key");
        try argv.append(trust);
        try argv.append("--handler");
        try argv.append(handler_path.?);
        try argv.append("--handler-trust-key");
        try argv.append(trust);
        var child = try IpcChild.spawn(m.alloc, argv.items, m.fail);
        defer child.close();
        const deadline = util.nowMillis() + @as(i64, @intCast(PROBE_TIMEOUT_MS));
        var handshake_request = util.objAlloc(m.alloc);
        try util.putStr(&handshake_request, "method", "handshake");
        try util.putStr(&handshake_request, "requestId", "rillml-probe-handshake");
        try util.putInt(&handshake_request, "apiVersion", SUPPORTED_API_VERSION);
        try util.putStr(&handshake_request, "clientName", "rill-xray-agent");
        try util.putStr(&handshake_request, "clientVersion", "1.0.0");
        const handshake = try child.call(m.alloc, handshake_request, deadline, m.fail);

        const capabilities = util.get(handshake, "effectiveCapabilities");
        const caps_ok = if (capabilities) |caps| util.isArr(caps) and caps.array.items.len > 0 else false;
        const kind_ok = eql(util.getStr(handshake, "kind") orelse "", "handshake");
        const request_ok = eql(util.getStr(handshake, "requestId") orelse "", "rillml-probe-handshake");
        const api_ok = (util.getInt(handshake, "apiVersion") orelse -1) == SUPPORTED_API_VERSION;
        const version_ok = if (expected_version) |want|
            eql(util.getStr(handshake, "runtimeVersion") orelse "", want)
        else
            true;
        const model_ok = if (expected_model_version) |want|
            eql(util.getStr(handshake, "modelPackVersion") orelse "", want)
        else
            true;
        const handler_ok = if (expected_handler_version) |want|
            eql(util.getStr(handshake, "handlerVersion") orelse "", want)
        else
            true;
        var checks = util.objAlloc(m.alloc);
        try util.putBool(&checks, "kind", kind_ok);
        try util.putBool(&checks, "requestId", request_ok);
        try util.putBool(&checks, "apiVersion", api_ok);
        try util.putBool(&checks, "runtimeVersion", version_ok);
        try util.putBool(&checks, "modelPackVersion", model_ok);
        try util.putBool(&checks, "handlerVersion", handler_ok);
        try util.putBool(&checks, "capabilities", caps_ok);
        const all_ok = kind_ok and request_ok and api_ok and version_ok and model_ok and handler_ok and caps_ok;
        if (!all_ok) {
            return failf(m.fail, "IPC handshake incompatible: {s}", .{try util.canonicalAlloc(m.alloc, handshake)});
        }

        var health_request = util.objAlloc(m.alloc);
        try util.putStr(&health_request, "method", "health");
        try util.putStr(&health_request, "requestId", "rillml-probe-health");
        try util.putInt(&health_request, "apiVersion", SUPPORTED_API_VERSION);
        const health = try child.call(m.alloc, health_request, deadline, m.fail);
        const healthy_ok = util.getBool(health, "healthy") orelse false;
        if (!eql(util.getStr(health, "kind") orelse "", "health") or
            !eql(util.getStr(health, "requestId") orelse "", "rillml-probe-health") or
            (util.getInt(health, "apiVersion") orelse -1) != SUPPORTED_API_VERSION or
            !healthy_ok)
        {
            return failf(m.fail, "runtime health probe failed: {s}", .{try util.canonicalAlloc(m.alloc, health)});
        }

        var out = util.objAlloc(m.alloc);
        try util.putStr(&out, "probe", "handshake");
        try util.putBool(&out, "executes", true);
        try putOptionalStr(&out, "runtimeVersion", util.getStr(handshake, "runtimeVersion"));
        try putOptionalStr(&out, "modelPackId", util.getStr(handshake, "modelPackId"));
        try putOptionalStr(&out, "handlerId", util.getStr(handshake, "handlerId"));
        if (capabilities) |caps| try util.put(&out, "effectiveCapabilities", caps) else try util.put(&out, "effectiveCapabilities", .null);
        try util.put(&out, "checks", checks);
        return out;
    }

    const result = proc.run(m.alloc, &.{ runtime_path, "--help" }, PROBE_TIMEOUT_MS, 1024 * 1024) catch
        return failf(m.fail, "failed to execute runtime: {s}", .{runtime_path});
    if (result.code != 0) {
        const detail = std.mem.trim(u8, result.output, " \t\r\n");
        return failf(m.fail, "runtime --help exited {d}: '{s}'", .{ result.code, detail[0..@min(detail.len, 256)] });
    }
    var out = util.objAlloc(m.alloc);
    try util.putStr(&out, "probe", "lightweight");
    try util.putBool(&out, "executes", true);
    try util.putInt(&out, "exitCode", 0);
    return out;
}

// ------------------------------------------------------------- filesystem

fn groupId(alloc: Allocator, name: []const u8) ?u32 {
    const data = fs.readFileAlloc(alloc, "/etc/group", 1024 * 1024) catch return null;
    var it = std.mem.splitScalar(u8, data, '\n');
    while (it.next()) |line| {
        if (line.len == 0) continue;
        var fields = std.mem.splitScalar(u8, line, ':');
        const gname = fields.next() orelse continue;
        if (!eql(gname, name)) continue;
        _ = fields.next() orelse continue;
        const gid = fields.next() orelse continue;
        return std.fmt.parseInt(u32, gid, 10) catch null;
    }
    return null;
}

fn chownGroup(path: []const u8, gid: ?u32) void {
    const g = gid orelse return;
    if (linux.geteuid() != 0) return;
    const z = std.heap.page_allocator.allocSentinel(u8, path.len, 0) catch return;
    defer std.heap.page_allocator.free(z);
    @memcpy(z[0..path.len], path);
    _ = linux.fchownat(linux.AT.FDCWD, z, 0, g, linux.AT.SYMLINK_NOFOLLOW);
}

// ---------------------------------------------------------------- manager

const StateTxn = struct {
    m: *Manager,
    dir: []const u8,
    journal: Value,

    fn begin(m: *Manager) !StateTxn {
        try fs.mkdirp(m.root);
        var rand: [8]u8 = undefined;
        util.randomBytes(&rand);
        const dir = try std.fmt.allocPrint(m.alloc, "{s}/.txn-{s}", .{ m.root, std.fmt.bytesToHex(rand, .lower) });
        fs.mkdirp(dir) catch return failf(m.fail, "cannot create lifecycle transaction directory", .{});
        const st = fs.statTry(dir) catch null;
        if (st == null or !linux.S.ISDIR(st.?.mode)) {
            return failf(m.fail, "cannot create lifecycle transaction directory", .{});
        }
        var journal = util.objAlloc(m.alloc);
        try util.putStr(&journal, "status", "prepared");
        const sources = [_]struct { name: []const u8, path: []const u8 }{
            .{ .name = "current", .path = try m.path("/current/rill-runtime") },
            .{ .name = "rollback", .path = try m.path("/rollback/rill-runtime") },
            .{ .name = "state", .path = try m.path("/state.json") },
        };
        for (sources) |src| {
            if (fs.isSymlink(src.path)) return failf(m.fail, "unsafe transaction source: {s}", .{src.path});
            const is_file = fs.isRegularNoFollow(src.path);
            try util.putBool(&journal, src.name, is_file);
            if (is_file) {
                const snapshot = try std.fmt.allocPrint(m.alloc, "{s}/{s}", .{ dir, src.name });
                fs.copyFile(src.path, snapshot, 0o600) catch
                    return failf(m.fail, "cannot snapshot {s}", .{src.name});
                fs.fsyncFile(snapshot) catch
                    return failf(m.fail, "cannot fsync lifecycle snapshot", .{});
            }
        }
        try fs.writeJson(m.alloc, try std.fmt.allocPrint(m.alloc, "{s}/journal.json", .{dir}), journal, 0o600);
        try fs.fsyncDir(dir);
        try fs.fsyncDir(m.root);
        return .{ .m = m, .dir = dir, .journal = journal };
    }

    fn commit(self: *StateTxn) !void {
        const m = self.m;
        for ([_][]const u8{ try m.path("/current"), try m.path("/rollback"), m.root }) |p| {
            if (fs.isDirNoFollow(p)) fs.fsyncDir(p) catch {};
        }
        try util.putStr(&self.journal, "status", "committed");
        try fs.writeJson(m.alloc, try std.fmt.allocPrint(m.alloc, "{s}/journal.json", .{self.dir}), self.journal, 0o600);
        try fs.fsyncDir(m.root);
        try fs.removeTree(self.dir);
        try fs.fsyncDir(m.root);
    }

    fn abort(self: *StateTxn) void {
        restoreTransaction(self.m, self.dir) catch {};
    }
};

fn restoreTransaction(m: *Manager, dir: []const u8) !void {
    const journal_path = try std.fmt.allocPrint(m.alloc, "{s}/journal.json", .{dir});
    if (fs.isSymlink(journal_path) or !fs.isRegularNoFollow(journal_path)) {
        return failf(m.fail, "unsafe lifecycle journal", .{});
    }
    const parsed = fs.readJson(m.alloc, journal_path) catch
        return failf(m.fail, "unreadable lifecycle journal", .{});
    const journal = parsed.value;
    if (eql(util.getStr(journal, "status") orelse "", "committed")) {
        try fs.removeTree(dir);
        return;
    }
    const targets = [_]struct { name: []const u8, dest: []const u8 }{
        .{ .name = "current", .dest = try m.path("/current/rill-runtime") },
        .{ .name = "rollback", .dest = try m.path("/rollback/rill-runtime") },
    };
    for (targets) |target| {
        const snapshot = try std.fmt.allocPrint(m.alloc, "{s}/{s}", .{ dir, target.name });
        if (util.getBool(journal, target.name) orelse false) {
            if (fs.isSymlink(snapshot) or !fs.isRegularNoFollow(snapshot)) {
                return failf(m.fail, "unsafe transaction snapshot: {s}", .{snapshot});
            }
            const parent = fs.dirname(target.dest);
            try fs.mkdirp(parent);
            var rand: [8]u8 = undefined;
            util.randomBytes(&rand);
            const temp = try std.fmt.allocPrint(m.alloc, "{s}/.{s}.restore.{s}", .{
                parent,
                std.fs.path.basename(target.dest),
                std.fmt.bytesToHex(rand, .lower),
            });
            fs.copyFile(snapshot, temp, BIN_MODE) catch
                return failf(m.fail, "cannot restore {s}", .{target.name});
            fs.fsyncFile(temp) catch return failf(m.fail, "cannot fsync restored snapshot", .{});
            fs.rename(temp, target.dest) catch
                return failf(m.fail, "cannot restore {s}", .{target.name});
        } else {
            fs.unlink(target.dest);
        }
    }
    const state_snapshot = try std.fmt.allocPrint(m.alloc, "{s}/state", .{dir});
    const state_path = try m.path("/state.json");
    if (util.getBool(journal, "state") orelse false) {
        if (fs.isSymlink(state_snapshot) or !fs.isRegularNoFollow(state_snapshot)) {
            return failf(m.fail, "unsafe transaction state snapshot", .{});
        }
        const bytes = try fs.readFileAlloc(m.alloc, state_snapshot, 4 * 1024 * 1024);
        try fs.writeAtomic(state_path, bytes, STATE_MODE);
    } else {
        fs.unlink(state_path);
    }
    for ([_][]const u8{ try m.path("/current"), try m.path("/rollback"), m.root }) |p| {
        if (fs.isDirNoFollow(p)) fs.fsyncDir(p) catch {};
    }
    try fs.removeTree(dir);
    try fs.fsyncDir(m.root);
}

const SharedLock = union(enum) { acquired: fs.FileLock, absent, busy };

pub const Manager = struct {
    alloc: Allocator,
    root: []const u8,
    fail: *Failure,
    index_url: []const u8 = STABLE_INDEX_URL,
    pub_hex: []const u8 = DEFAULT_PUBLIC_KEY_HEX,
    key_id: []const u8 = DEFAULT_PUBLISHER_KEY_ID,
    channel: []const u8 = "stable",
    api_version: i64 = SUPPORTED_API_VERSION,
    expected_release_version: ?[]const u8 = null,
    timeout_ms: u64 = DEFAULT_TIMEOUT_MS,
    attempts: u32 = DEFAULT_ATTEMPTS,

    fn path(self: *Manager, suffix: []const u8) ![]const u8 {
        return std.fmt.allocPrint(self.alloc, "{s}{s}", .{ self.root, suffix });
    }

    fn readState(self: *Manager) ?Value {
        const state_path = self.path("/state.json") catch return null;
        if (fs.isSymlink(state_path)) return null;
        const f = fs.openReadNoFollow(state_path) catch return null;
        defer f.close();
        const st = fs.fdStat(f) catch return null;
        if (!linux.S.ISREG(st.mode)) return null;
        if (st.mode & 0o022 != 0) return null;
        if (linux.geteuid() == 0 and st.uid != 0) return null;
        const data = f.readToEndAlloc(self.alloc, 4 * 1024 * 1024) catch return null;
        const parsed = util.parse(self.alloc, data) catch return null;
        if (!util.isObj(parsed.value)) return null;
        return util.clone(self.alloc, parsed.value) catch null;
    }

    fn writeState(self: *Manager, state: Value) !void {
        try fs.writeJson(self.alloc, try self.path("/state.json"), state, STATE_MODE);
        self.ensureGroupReadable();
    }

    fn hasPendingTransaction(self: *Manager) bool {
        const names = fs.listNamesStrict(self.alloc, self.root) catch return false;
        for (names) |name| {
            if (startsWith(name, ".txn-")) return true;
        }
        return false;
    }

    /// Root keeps ownership/write access; group members only read/traverse so
    /// the unprivileged Runtime can reflect the verified tree over IPC.
    fn ensureGroupReadable(self: *Manager) void {
        if (!fs.exists(self.root)) return;
        const gid = groupId(self.alloc, RILL_GROUP);
        const targets = [_]struct { suffix: []const u8, mode: u32 }{
            .{ .suffix = "", .mode = ROOT_MODE },
            .{ .suffix = "/current", .mode = ROOT_MODE },
            .{ .suffix = "/rollback", .mode = ROOT_MODE },
            .{ .suffix = "/staging", .mode = ROOT_MODE },
            .{ .suffix = "/.lifecycle.lock", .mode = STATE_MODE },
            .{ .suffix = "/state.json", .mode = STATE_MODE },
            .{ .suffix = "/current/rill-runtime", .mode = BIN_MODE },
            .{ .suffix = "/rollback/rill-runtime", .mode = BIN_MODE },
        };
        for (targets) |target| {
            const p = self.path(target.suffix) catch continue;
            if (!fs.exists(p)) continue;
            fs.chmod(p, target.mode);
            chownGroup(p, gid);
        }
    }

    fn lockExclusive(self: *Manager) !fs.FileLock {
        try fs.mkdirp(self.root);
        if (!ancestorsAreRealDirs(self.root)) return failf(self.fail, "unsafe path: {s}", .{self.root});
        const lock_path = try self.path("/.lifecycle.lock");
        const lock = fs.FileLock.acquire(lock_path) catch
            return failf(self.fail, "cannot acquire the RillML lifecycle lock", .{});
        fs.chmod(lock_path, STATE_MODE);
        chownGroup(lock_path, groupId(self.alloc, RILL_GROUP));
        return lock;
    }

    fn lockShared(self: *Manager) SharedLock {
        if (!fs.exists(self.root)) return .absent;
        const lock_path = self.path("/.lifecycle.lock") catch return .absent;
        if (!fs.exists(lock_path)) return .absent;
        var waited: u64 = 0;
        while (true) {
            const got = fs.FileLock.tryAcquireShared(lock_path) catch return .busy;
            if (got) |lock| return .{ .acquired = lock };
            if (waited >= LOCK_WAIT_TIMEOUT_MS) return .busy;
            util.sleepMillis(LOCK_WAIT_STEP_MS);
            waited += LOCK_WAIT_STEP_MS;
        }
    }

    // ------------------------------------------------------------- status

    fn statusUnavailable(self: *Manager, reason: []const u8) !Value {
        var o = util.objAlloc(self.alloc);
        try util.putInt(&o, "schemaVersion", 1);
        try util.putBool(&o, "supported", true);
        const probe = detectPlatformMaybe(self.alloc);
        if (probe.platform) |p| try util.put(&o, "platform", try platformValue(self.alloc, p)) else try util.put(&o, "platform", .null);
        try util.putStr(&o, "channel", self.channel);
        try util.putInt(&o, "requiredApiVersion", self.api_version);
        try util.putBool(&o, "available", false);
        try util.putStr(&o, "unavailableReason", reason);
        try util.put(&o, "current", .null);
        try util.put(&o, "rollback", .null);
        return o;
    }

    fn statusValue(self: *Manager) !Value {
        const probe = detectPlatformMaybe(self.alloc);
        if (probe.platform == null) {
            var o = util.objAlloc(self.alloc);
            try util.putInt(&o, "schemaVersion", 1);
            try util.putBool(&o, "supported", false);
            try util.put(&o, "platform", .null);
            try util.putStr(&o, "channel", self.channel);
            try util.putInt(&o, "requiredApiVersion", self.api_version);
            try util.putBool(&o, "available", false);
            try util.putStr(&o, "unavailableReason", probe.reason orelse "unsupported platform");
            try util.put(&o, "current", .null);
            try util.put(&o, "rollback", .null);
            return o;
        }
        return self.statusDetailed(probe.platform.?);
    }

    fn statusDetailed(self: *Manager, platform: Platform) !Value {
        const state = self.readState() orelse util.objAlloc(self.alloc);
        const pending = self.hasPendingTransaction();
        const current_bin = try self.path("/current/rill-runtime");
        const rollback_bin = try self.path("/rollback/rill-runtime");
        const state_version = util.getStr(state, "version");
        var current_value: Value = .null;
        if (!pending and state_version != null and state_version.?.len > 0) {
            const record: Value = util.get(state, "currentRecord") orelse .null;
            if (try rillml_state.verifiedFile(self.alloc, self.root, "current/rill-runtime", record)) {
                var current = util.objAlloc(self.alloc);
                try util.putStr(&current, "version", state_version.?);
                try putOptionalStr(&current, "artifactId", util.getStr(state, "artifactId"));
                try util.putStr(&current, "path", current_bin);
                try putOptionalInt(&current, "activatedAtEpochSeconds", util.getInt(state, "activatedAtEpochSeconds"));
                try putOptional(&current, "probe", util.get(state, "probe"));
                current_value = current;
            }
        }
        const rollback_version = util.getStr(state, "rollbackVersion");
        var rollback_value: Value = .null;
        if (!pending and rollback_version != null and rollback_version.?.len > 0) {
            const record: Value = util.get(state, "rollbackRecord") orelse .null;
            if (try rillml_state.verifiedFile(self.alloc, self.root, "rollback/rill-runtime", record)) {
                var rollback = util.objAlloc(self.alloc);
                try util.putStr(&rollback, "version", rollback_version.?);
                try putOptionalStr(&rollback, "artifactId", util.getStr(state, "rollbackArtifactId"));
                try util.putStr(&rollback, "path", rollback_bin);
                rollback_value = rollback;
            }
        }
        const available = util.isObj(current_value);
        var reason_text: ?[]const u8 = null;
        if (pending) {
            reason_text = "recovery-required";
        } else if (state_version != null and state_version.?.len > 0 and !available) {
            reason_text = "unverified-current";
        }
        var o = util.objAlloc(self.alloc);
        try util.putInt(&o, "schemaVersion", 1);
        try util.putBool(&o, "supported", true);
        try util.put(&o, "platform", try platformValue(self.alloc, platform));
        try util.putStr(&o, "channel", self.channel);
        try util.putInt(&o, "requiredApiVersion", self.api_version);
        try util.putBool(&o, "available", available);
        try putOptionalStr(&o, "unavailableReason", reason_text);
        try util.put(&o, "current", current_value);
        try util.put(&o, "rollback", rollback_value);
        return o;
    }

    pub fn status(self: *Manager) !Value {
        const lock = self.lockShared();
        switch (lock) {
            .acquired => |acquired| {
                var held = acquired;
                defer held.release();
                return self.statusValue();
            },
            .absent => return self.statusValue(),
            // A lifecycle writer holds the lock longer than the bounded wait:
            // report recovery-required rather than an unlocked verified read.
            .busy => return self.statusUnavailable("recovery-required"),
        }
    }

    // ------------------------------------------------------------ resolve

    fn fetchReleaseIndex(self: *Manager) ![]const u8 {
        const url = self.index_url;
        try validateHttpsUrl(url, self.fail);
        var rand: [8]u8 = undefined;
        util.randomBytes(&rand);
        const tmpdir = util.getenv("TMPDIR") orelse "/tmp";
        const temp = try std.fmt.allocPrint(self.alloc, "{s}/.rillml-index.{s}", .{
            tmpdir,
            std.fmt.bytesToHex(rand, .lower),
        });
        defer fs.unlink(temp);
        try httpsFetchToFile(self.alloc, url, temp, self.timeout_ms, self.attempts, MAX_INDEX_BYTES, self.fail);
        const data = fs.readFileAlloc(self.alloc, temp, MAX_INDEX_BYTES) catch
            return failf(self.fail, "release index could not be read back", .{});
        return data;
    }

    pub fn resolve(self: *Manager) !Value {
        const probe = detectPlatformMaybe(self.alloc);
        const platform = probe.platform orelse
            return failf(self.fail, "{s}", .{probe.reason orelse "unsupported platform"});
        const text = try self.fetchReleaseIndex();
        const payload = try parseReleaseIndex(self.alloc, text, self.key_id, self.pub_hex, self.channel, self.fail);
        const artifact = try selectRuntimeArtifact(
            self.alloc,
            payload,
            platform.os,
            platform.arch,
            platform.libc,
            self.api_version,
            self.channel,
            self.fail,
        );
        const version = util.getStr(artifact, "version") orelse "";
        if (self.expected_release_version) |expected| {
            if (!eql(version, expected)) {
                return failf(
                    self.fail,
                    "selected stable release {s} != audited expected release {s}",
                    .{ version, expected },
                );
            }
        }
        var o = util.objAlloc(self.alloc);
        try util.put(&o, "platform", try platformValue(self.alloc, platform));
        try util.putStr(&o, "indexUrl", self.index_url);
        try putOptionalStr(&o, "channel", util.getStr(payload, "channel"));
        try putOptionalStr(&o, "publisherKeyId", util.getStr(payload, "publisherKeyId"));
        try util.putStr(&o, "version", version);
        try util.put(&o, "artifact", artifact);
        try util.put(&o, "payload", payload);
        try putOptionalStr(&o, "expectedReleaseVersion", self.expected_release_version);
        try util.putStr(&o, "selectedReleaseVersion", version);
        return o;
    }

    // ----------------------------------------------------------- download

    fn downloadArtifact(self: *Manager, artifact: Value) ![]const u8 {
        const url = util.getStr(artifact, "url") orelse
            return failf(self.fail, "artifact missing/invalid field 'url'", .{});
        try validateHttpsUrl(url, self.fail);
        const staging = try self.path("/staging");
        try fs.mkdirp(staging);
        if (!ancestorsAreRealDirs(staging)) return failf(self.fail, "unsafe staging path: {s}", .{staging});
        fs.chmod(staging, ROOT_MODE);
        chownGroup(staging, groupId(self.alloc, RILL_GROUP));
        const name = try artifactFileName(self.alloc, url, self.fail);
        const target = try std.fmt.allocPrint(self.alloc, "{s}/{s}", .{ staging, name });
        if (fs.isSymlink(target)) return failf(self.fail, "staging path is a symlink: {s}", .{target});
        const declared = util.getInt(artifact, "size") orelse 0;
        if (declared <= 0 or declared > MAX_SAFE_INTEGER) {
            return failf(self.fail, "artifact size outside accepted bounds", .{});
        }
        if (@as(u64, @intCast(declared)) > MAX_ARTIFACT_BYTES) {
            return failf(self.fail, "artifact size outside accepted bounds", .{});
        }
        var rand: [8]u8 = undefined;
        util.randomBytes(&rand);
        const temp = try std.fmt.allocPrint(self.alloc, "{s}/.{s}.download.{s}", .{
            staging,
            name,
            std.fmt.bytesToHex(rand, .lower),
        });
        defer fs.unlink(temp);
        const max_bytes: u64 = @min(MAX_ARTIFACT_BYTES, @as(u64, @intCast(declared)));
        try httpsFetchToFile(self.alloc, url, temp, self.timeout_ms, self.attempts, max_bytes, self.fail);
        fs.chmod(temp, 0o600);
        // Size + digest before anything is promoted.
        const st = fs.statTry(temp) catch null;
        if (st == null or !linux.S.ISREG(st.?.mode)) {
            return failf(self.fail, "{s}: artifact is not a regular file", .{name});
        }
        if (st.?.size != @as(u64, @intCast(declared))) {
            return failf(self.fail, "{s}: size or SHA-256 mismatch", .{name});
        }
        const actual = fs.fileSha256NoFollow(temp) catch
            return failf(self.fail, "{s}: artifact could not be hashed", .{name});
        if (!eql(&actual, util.getStr(artifact, "sha256") orelse "")) {
            return failf(self.fail, "{s}: size or SHA-256 mismatch", .{name});
        }
        fs.chmod(temp, BIN_MODE);
        fs.rename(temp, target) catch
            return failf(self.fail, "{s}: could not promote the staged artifact", .{name});
        fs.fsyncDir(staging) catch {};
        try verifyArtifactFile(artifact, target, self.fail);
        return target;
    }

    /// A staged runtime may be published as a plain binary or as a tar; either
    /// way the verified bytes are the only authority, and an archive is only
    /// unpacked inside `staging/` with the whitelist enforced.
    fn prepareStagedRuntime(self: *Manager, staged_file: []const u8) ![]const u8 {
        const bytes = fs.readFileAlloc(self.alloc, staged_file, MAX_ARTIFACT_BYTES) catch
            return failf(self.fail, "staged artifact could not be read", .{});
        if (bytes.len >= 512 and isTarBytes(bytes)) {
            const dir = try std.fmt.allocPrint(self.alloc, "{s}.d", .{staged_file});
            fs.removeTree(dir) catch {};
            try fs.mkdirp(dir);
            const entries = try extractTarSafe(self.alloc, dir, bytes, self.fail);
            var found: ?[]const u8 = null;
            var count: usize = 0;
            for (entries) |entry| {
                if (entry.is_dir) continue;
                if (!eql(std.fs.path.basename(entry.name), RUNTIME_BINARY_NAME)) continue;
                count += 1;
                found = try std.fmt.allocPrint(self.alloc, "{s}/{s}", .{ dir, entry.name });
            }
            if (count != 1) {
                return failf(self.fail, "archive must contain exactly one {s} binary (found {d})", .{ RUNTIME_BINARY_NAME, count });
            }
            fs.chmod(found.?, BIN_MODE);
            return found.?;
        }
        return staged_file;
    }

    // ----------------------------------------------------------- activate

    fn activate(self: *Manager, artifact: Value, staged: []const u8, probe_result: Value, resolved: Value) !void {
        var txn = try StateTxn.begin(self);
        activateInner(self, artifact, staged, probe_result, resolved) catch |err| {
            txn.abort();
            return err;
        };
        try txn.commit();
    }

    fn rollbackState(self: *Manager) !Value {
        const rollback_bin = try self.path("/rollback/rill-runtime");
        const state = self.readState() orelse util.objAlloc(self.alloc);
        const record: Value = util.get(state, "rollbackRecord") orelse .null;
        if (!try rillml_state.verifiedFile(self.alloc, self.root, "rollback/rill-runtime", record)) {
            return failf(self.fail, "no previous-good runtime available to restore", .{});
        }
        const current_bin = try self.path("/current/rill-runtime");
        const old_version = util.getStr(state, "version");
        const old_artifact = util.getStr(state, "artifactId");
        const old_record: Value = util.get(state, "currentRecord") orelse .null;
        const new_version = util.getStr(state, "rollbackVersion");
        const new_artifact = util.getStr(state, "rollbackArtifactId");
        const new_record: Value = util.get(state, "rollbackRecord") orelse .null;

        var txn = try StateTxn.begin(self);
        rollbackInner(self, state, old_version, old_artifact, old_record, new_version, new_artifact, new_record, current_bin, rollback_bin) catch |err| {
            txn.abort();
            return err;
        };
        try txn.commit();
        return self.statusValue();
    }
};

fn activateInner(
    m: *Manager,
    artifact: Value,
    staged: []const u8,
    probe_result: Value,
    resolved: Value,
) !void {
    try fs.mkdirp(m.root);
    const current_dir = try m.path("/current");
    const rollback_dir = try m.path("/rollback");
    for ([_][]const u8{ current_dir, rollback_dir }) |p| {
        if (fs.isSymlink(p)) return failf(m.fail, "managed path is a symlink: {s}", .{p});
    }
    const current_bin = try m.path("/current/rill-runtime");
    const rollback_bin = try m.path("/rollback/rill-runtime");
    const prior_state = m.readState() orelse util.objAlloc(m.alloc);
    const prior_record: Value = util.get(prior_state, "currentRecord") orelse .null;
    const previous_good = try rillml_state.verifiedFile(m.alloc, m.root, "current/rill-runtime", prior_record);

    if (previous_good) {
        try fs.mkdirp(rollback_dir);
        if (fs.isSymlink(rollback_bin)) {
            return failf(m.fail, "managed path is a symlink: {s}", .{rollback_bin});
        }
        fs.unlink(rollback_bin);
        fs.rename(current_bin, rollback_bin) catch
            return failf(m.fail, "cannot preserve the previous-good runtime", .{});
        fs.chmod(rollback_bin, BIN_MODE);
    }
    try fs.mkdirp(current_dir);
    fs.unlink(current_bin);
    fs.rename(staged, current_bin) catch
        return failf(m.fail, "cannot activate the staged runtime", .{});
    fs.chmod(current_bin, BIN_MODE);
    fs.fsyncDir(current_dir) catch {};
    fs.fsyncDir(m.root) catch {};

    const artifact_sha = util.getStr(artifact, "sha256") orelse "";
    const artifact_size = util.getInt(artifact, "size") orelse 0;
    const artifact_version = util.getStr(artifact, "version") orelse "";
    const payload: Value = util.get(resolved, "payload") orelse util.objAlloc(m.alloc);
    const index_digest = try util.digestHex(m.alloc, payload);

    var record = util.objAlloc(m.alloc);
    try util.putStr(&record, "sha256", artifact_sha);
    try util.putInt(&record, "size", artifact_size);
    try util.putStr(&record, "indexSha256", try m.alloc.dupe(u8, &index_digest));
    try putOptionalStr(&record, "publisherKeyId", util.getStr(resolved, "publisherKeyId"));
    try util.putStr(&record, "version", artifact_version);
    try putOptional(&record, "platform", util.get(resolved, "platform"));
    try putOptionalInt(&record, "runtimeApiVersion", util.getInt(artifact, "runtimeApiVersion"));
    try putOptionalStr(&record, "artifactId", util.getStr(artifact, "id"));
    try util.put(&record, "probe", probe_result);

    const old_version = util.getStr(prior_state, "version");
    const old_artifact = util.getStr(prior_state, "artifactId");
    const old_record: Value = util.get(prior_state, "currentRecord") orelse .null;
    const kept_version = util.getStr(prior_state, "rollbackVersion");
    const kept_artifact = util.getStr(prior_state, "rollbackArtifactId");
    const kept_record: Value = util.get(prior_state, "rollbackRecord") orelse .null;

    var state = prior_state;
    try util.putStr(&state, "version", artifact_version);
    try putOptionalStr(&state, "artifactId", util.getStr(artifact, "id"));
    try putOptionalStr(&state, "targetOs", util.getStr(artifact, "targetOs"));
    try putOptionalStr(&state, "targetArch", util.getStr(artifact, "targetArch"));
    try putOptionalStr(&state, "targetLibc", util.getStr(artifact, "targetLibc"));
    try putOptionalInt(&state, "runtimeApiVersion", util.getInt(artifact, "runtimeApiVersion"));
    try util.putStr(&state, "source", "rill-ml-stable-index");
    try util.putInt(&state, "activatedAtEpochSeconds", util.nowSeconds());
    try util.put(&state, "probe", probe_result);
    if (previous_good) {
        try putOptionalStr(&state, "rollbackVersion", old_version);
        try putOptionalStr(&state, "rollbackArtifactId", old_artifact);
        try util.put(&state, "rollbackRecord", old_record);
    } else {
        try putOptionalStr(&state, "rollbackVersion", kept_version);
        try putOptionalStr(&state, "rollbackArtifactId", kept_artifact);
        try util.put(&state, "rollbackRecord", kept_record);
    }
    try util.put(&state, "currentRecord", record);
    try m.writeState(state);
}

fn rollbackInner(
    m: *Manager,
    state: Value,
    old_version: ?[]const u8,
    old_artifact: ?[]const u8,
    old_record: Value,
    new_version: ?[]const u8,
    new_artifact: ?[]const u8,
    new_record: Value,
    current_bin: []const u8,
    rollback_bin: []const u8,
) !void {
    if (fs.isRegularNoFollow(current_bin) and !fs.isSymlink(current_bin)) fs.unlink(current_bin);
    try fs.mkdirp(fs.dirname(current_bin));
    if (fs.isSymlink(rollback_bin)) return failf(m.fail, "managed path is a symlink: {s}", .{rollback_bin});
    fs.rename(rollback_bin, current_bin) catch
        return failf(m.fail, "cannot restore the previous-good runtime", .{});
    fs.chmod(current_bin, BIN_MODE);
    var next = state;
    try putOptionalStr(&next, "rollbackVersion", old_version);
    try putOptionalStr(&next, "rollbackArtifactId", old_artifact);
    try util.put(&next, "rollbackRecord", old_record);
    try putOptionalStr(&next, "version", new_version);
    try putOptionalStr(&next, "artifactId", new_artifact);
    try util.put(&next, "currentRecord", new_record);
    try m.writeState(next);
}

fn recoverTransactions(m: *Manager) !void {
    try fs.mkdirp(m.root);
    const names = fs.listNamesStrict(m.alloc, m.root) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    std.mem.sort([]u8, names, {}, struct {
        fn lt(_: void, a: []u8, b: []u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lt);
    for (names) |name| {
        if (!startsWith(name, ".txn-")) continue;
        const dir = try std.fmt.allocPrint(m.alloc, "{s}/{s}", .{ m.root, name });
        const st = fs.statTry(dir) catch
            return failf(m.fail, "unsafe lifecycle transaction entry: {s}", .{dir});
        if (st == null or !linux.S.ISDIR(st.?.mode)) {
            return failf(m.fail, "unsafe lifecycle transaction entry: {s}", .{dir});
        }
        const journal_path = try std.fmt.allocPrint(m.alloc, "{s}/journal.json", .{dir});
        if (!fs.exists(journal_path)) {
            fs.removeTree(dir) catch {};
            continue;
        }
        // Clear any earlier message so the wrap below describes this failure.
        m.fail.message = "";
        restoreTransaction(m, dir) catch |err| {
            if (m.fail.message.len > 0) {
                return failf(m.fail, "Runtime recovery required at {s}: {s}", .{ dir, m.fail.message });
            }
            return failf(m.fail, "Runtime recovery required at {s}: {s}", .{ dir, @errorName(err) });
        };
    }
}

// ------------------------------------------------------------- operations

fn installLocked(m: *Manager, probe: []const u8, allow_downgrade: bool) !Value {
    const resolved = try m.resolve();
    const artifact: Value = util.get(resolved, "artifact") orelse
        return failf(m.fail, "release index has no artifacts", .{});
    const status = try m.statusValue();
    const current_version = if (util.getBool(status, "available") orelse false)
        util.getStr(m.readState() orelse util.objAlloc(m.alloc), "version")
    else
        null;
    if (current_version) |installed| {
        if (!allow_downgrade) {
            const want = semverParse(util.getStr(artifact, "version") orelse "") orelse
                return failf(m.fail, "unsupported stable semantic version", .{});
            const have = semverParse(installed) orelse
                return failf(m.fail, "unsupported stable semantic version: '{s}'", .{installed});
            if (semverLess(want, have)) {
                return failf(
                    m.fail,
                    "stable index runtime {s} < installed {s}; refusing downgrade (explicit allow_downgrade=True required)",
                    .{ util.getStr(artifact, "version") orelse "", installed },
                );
            }
        }
    }

    const staged_file = try m.downloadArtifact(artifact);
    const staged = try m.prepareStagedRuntime(staged_file);
    var model: ?Value = null;
    var handler: ?Value = null;
    var model_path: ?[]const u8 = null;
    var handler_path: ?[]const u8 = null;
    if (eql(probe, "handshake")) {
        const payload: Value = util.get(resolved, "payload") orelse util.objAlloc(m.alloc);
        const pair = try selectCompatibleModelAndHandler(m.alloc, payload, artifact, m.fail);
        model = pair.model;
        handler = pair.handler;
        model_path = try m.downloadArtifact(model.?);
        handler_path = try m.downloadArtifact(handler.?);
    }
    const probe_result = try probeRuntime(
        m,
        staged,
        util.getStr(artifact, "version"),
        if (model) |x| util.getStr(x, "version") else null,
        if (handler) |x| util.getStr(x, "version") else null,
        model_path,
        handler_path,
    );
    try m.activate(artifact, staged, probe_result, resolved);
    var out = util.objAlloc(m.alloc);
    try util.putBool(&out, "activated", true);
    try util.put(&out, "status", try m.statusValue());
    try util.put(&out, "probe", probe_result);
    return out;
}

fn upgradeLocked(m: *Manager, probe: []const u8, allow_downgrade: bool) !Value {
    const resolved = try m.resolve();
    const artifact: Value = util.get(resolved, "artifact") orelse
        return failf(m.fail, "release index has no artifacts", .{});
    const status = try m.statusValue();
    const current_version = if (util.getBool(status, "available") orelse false)
        util.getStr(m.readState() orelse util.objAlloc(m.alloc), "version")
    else
        null;
    if (current_version) |installed| {
        const want = semverParse(util.getStr(artifact, "version") orelse "") orelse
            return failf(m.fail, "unsupported stable semantic version", .{});
        const have = semverParse(installed) orelse
            return failf(m.fail, "unsupported stable semantic version: '{s}'", .{installed});
        if (semverLess(want, have)) {
            if (!allow_downgrade) {
                return failf(
                    m.fail,
                    "stable index runtime {s} < installed {s}; refusing downgrade",
                    .{ util.getStr(artifact, "version") orelse "", installed },
                );
            }
            return installLocked(m, probe, true);
        }
        if (semverEqual(want, have)) {
            var out = util.objAlloc(m.alloc);
            try util.putBool(&out, "upgraded", false);
            try util.putStr(&out, "reason", "already-current");
            try util.put(&out, "status", status);
            return out;
        }
    }
    return installLocked(m, probe, allow_downgrade);
}

pub fn dispatch(
    alloc: Allocator,
    root: []const u8,
    command: []const u8,
    opts: Options,
    failure: *Failure,
) !Value {
    if (linux.geteuid() != 0) {
        failure.code = "rootRequired";
        failure.message = "rillml lifecycle operations require root";
        return error.RillmlFailure;
    }
    if (!isSupportedCommand(command)) {
        failure.code = "unsupportedCommand";
        failure.message = std.fmt.allocPrint(
            std.heap.page_allocator,
            "unsupported rillml command: {s}",
            .{command},
        ) catch "unsupported rillml command";
        return error.RillmlFailure;
    }
    const index_url = util.getenv("RILLML_INDEX_URL") orelse STABLE_INDEX_URL;
    const expected = expectedReleaseVersion(alloc);
    if (expected) |version| {
        if (semverParse(version) == null) {
            return failf(failure, "unsupported stable semantic version: '{s}'", .{version});
        }
    }
    var manager = Manager{
        .alloc = alloc,
        .root = root,
        .fail = failure,
        .index_url = index_url,
        .expected_release_version = expected,
    };
    const result = runCommand(&manager, command, opts) catch |err| {
        if (failure.message.len == 0) {
            failure.message = std.fmt.allocPrint(
                std.heap.page_allocator,
                "rillml {s} failed: {s}",
                .{ command, @errorName(err) },
            ) catch "rillml operation failed";
            if (failure.code.len == 0) failure.code = "rillmlError";
        }
        return err;
    };
    return result;
}

fn isSupportedCommand(command: []const u8) bool {
    const known = [_][]const u8{ "status", "resolve", "install", "upgrade", "reinstall", "rollback" };
    for (known) |name| {
        if (eql(name, command)) return true;
    }
    return false;
}

fn runCommand(m: *Manager, command: []const u8, opts: Options) !Value {
    if (eql(command, "status")) return m.status();
    if (eql(command, "resolve")) return m.resolve();
    if (eql(command, "install")) {
        var lock = try m.lockExclusive();
        defer lock.release();
        try recoverTransactions(m);
        return installLocked(m, opts.probe, opts.allow_downgrade);
    }
    if (eql(command, "upgrade")) {
        var lock = try m.lockExclusive();
        defer lock.release();
        try recoverTransactions(m);
        return upgradeLocked(m, opts.probe, opts.allow_downgrade);
    }
    if (eql(command, "reinstall")) {
        var lock = try m.lockExclusive();
        defer lock.release();
        try recoverTransactions(m);
        const status = try m.statusValue();
        if (util.getBool(status, "available") orelse false) {
            var out = util.objAlloc(m.alloc);
            try util.putBool(&out, "reused", true);
            try util.put(&out, "status", status);
            return out;
        }
        return installLocked(m, opts.probe, opts.allow_downgrade);
    }
    if (eql(command, "rollback")) {
        var lock = try m.lockExclusive();
        defer lock.release();
        try recoverTransactions(m);
        const status = try m.rollbackState();
        var out = util.objAlloc(m.alloc);
        try util.putBool(&out, "rolledBack", true);
        try util.put(&out, "status", status);
        return out;
    }
    return failf(m.fail, "unsupported rillml command: {s}", .{command});
}

// ------------------------------------------------------------- provenance

fn selfExeDir(alloc: Allocator) ?[]const u8 {
    var buf: [4096]u8 = undefined;
    const rc = linux.readlink("/proc/self/exe", &buf, buf.len);
    const n = switch (linux.errno(rc)) {
        .SUCCESS => rc,
        else => return null,
    };
    if (n == 0 or n >= buf.len) return null;
    const dir = std.fs.path.dirname(buf[0..n]) orelse return null;
    return alloc.dupe(u8, dir) catch null;
}

fn provenanceCandidates(alloc: Allocator) []const []const u8 {
    var list = std.array_list.Managed([]const u8).init(alloc);
    if (util.getenv("RILL_PROVENANCE_PATH")) |p| list.append(p) catch {};
    list.append("/opt/rill-xray-agent/PROVENANCE/upstream.json") catch {};
    if (selfExeDir(alloc)) |dir| {
        list.append(std.fmt.allocPrint(alloc, "{s}/../PROVENANCE/upstream.json", .{dir}) catch "") catch {};
        list.append(std.fmt.allocPrint(alloc, "{s}/../../PROVENANCE/upstream.json", .{dir}) catch "") catch {};
        list.append(std.fmt.allocPrint(alloc, "{s}/PROVENANCE/upstream.json", .{dir}) catch "") catch {};
    }
    list.append("PROVENANCE/upstream.json") catch {};
    return list.toOwnedSlice() catch &[_][]const u8{};
}

/// Current audited upstream RillML release, read from local provenance. A
/// missing/unreadable/invalid document returns null (no pin → no expectation).
pub fn expectedReleaseVersion(alloc: Allocator) ?[]const u8 {
    return releaseVersionFrom(alloc, null);
}

fn releaseVersionFrom(alloc: Allocator, override_path: ?[]const u8) ?[]const u8 {
    const candidates: []const []const u8 = if (override_path) |single|
        @as([]const []const u8, &.{single})
    else
        provenanceCandidates(alloc);
    for (candidates) |candidate| {
        if (candidate.len == 0) continue;
        if (!fs.isRegularNoFollow(candidate)) continue;
        const data = fs.readFileAlloc(alloc, candidate, 1024 * 1024) catch continue;
        const parsed = util.parse(alloc, data) catch continue;
        const rillml = util.get(parsed.value, "rillMl") orelse continue;
        const version = util.getStr(rillml, "version") orelse continue;
        if (semverParse(version) == null) continue;
        return version;
    }
    return null;
}

// -------------------------------------------------------------- entrypoint

/// Standalone entrypoint for the module self-check build
/// (`zig build-exe src/rillml_lifecycle.zig`). It prints the pinned contract
/// this consumer enforces and never touches the network or the managed tree;
/// the lifecycle commands are reached through `main_cli.zig`/`dispatch`.
pub fn main(init: std.process.Init) !void {
    const alloc = init.gpa;
    util.setEnviron(init.minimal.environ);
    var out = util.objAlloc(alloc);
    try util.putStr(&out, "indexUrl", STABLE_INDEX_URL);
    try util.putStr(&out, "publisherKeyId", DEFAULT_PUBLISHER_KEY_ID);
    try util.putInt(&out, "indexSchemaVersion", INDEX_SCHEMA_VERSION);
    try util.putInt(&out, "runtimeApiVersion", SUPPORTED_API_VERSION);
    const probe = detectPlatformMaybe(alloc);
    if (probe.platform) |platform| {
        try util.put(&out, "platform", try platformValue(alloc, platform));
    } else {
        try util.put(&out, "platform", .null);
        try util.putStr(&out, "unavailableReason", probe.reason orelse "unsupported platform");
    }
    try util.putStr(&out, "transport", "curl-https-only");
    try util.putBool(&out, "ioInstalled", ioInstalled());
    try putOptionalStr(&out, "expectedReleaseVersion", expectedReleaseVersion(alloc));
    const text = try util.prettyAlloc(alloc, out);
    _ = linux.write(1, text.ptr, text.len);
    _ = linux.write(1, "\n", 1);
    // One-shot diagnostic: exit without unwinding so the process allocator's
    // (deliberately) retained request document is not reported as a leak.
    std.process.exit(0);
}

// ===================================================================== tests

const testing = std.testing;
const Ed = std.crypto.sign.Ed25519;

fn setOctal(dst: []u8, value: u64, digits: usize) void {
    var tmp: [32]u8 = undefined;
    const text = std.fmt.bufPrint(&tmp, "{o}", .{value}) catch "0";
    @memset(dst[0..digits], '0');
    const start = digits - @min(digits, text.len);
    @memcpy(dst[start .. start + text.len], text);
    if (dst.len > digits) {
        @memset(dst[digits..], 0);
        if (dst.len > digits + 1) dst[dst.len - 1] = ' ';
    }
}

/// Build one ustar member (test fixture only).
fn appendTarEntry(
    list: *std.array_list.Managed(u8),
    name: []const u8,
    typeflag: u8,
    data: []const u8,
    mode: u32,
) !void {
    if (name.len > 100) return error.NameTooLong;
    var header: [512]u8 = @splat(0);
    @memcpy(header[0..name.len], name);
    setOctal(header[100..108], mode, 7);
    setOctal(header[108..116], 0, 7);
    setOctal(header[116..124], 0, 7);
    setOctal(header[124..136], data.len, 11);
    setOctal(header[136..148], 0, 11);
    @memset(header[148..156], ' ');
    header[156] = typeflag;
    @memcpy(header[257..263], "ustar\x00");
    @memcpy(header[263..265], "00");
    var sum: u64 = 0;
    for (header) |b| sum += b;
    setOctal(header[148..156], sum, 6);
    try list.appendSlice(&header);
    if (data.len > 0) {
        try list.appendSlice(data);
        const pad = (512 - (data.len % 512)) % 512;
        if (pad > 0) {
            const zeros: [512]u8 = @splat(0);
            try list.appendSlice(zeros[0..pad]);
        }
    }
}

const TestKey = struct {
    pair: Ed.KeyPair,
    pub_hex: [64]u8,
    key_id: []const u8 = "test-2026-001",

    fn init(seed_byte: u8) TestKey {
        var seed: [32]u8 = undefined;
        for (&seed, 0..) |*b, i| b.* = seed_byte +% @as(u8, @intCast(i));
        const pair = Ed.KeyPair.generateDeterministic(seed) catch unreachable;
        return .{ .pair = pair, .pub_hex = std.fmt.bytesToHex(pair.public_key.toBytes(), .lower) };
    }

    fn pubHex(self: *const TestKey) []const u8 {
        return &self.pub_hex;
    }
};

fn makeArtifact(
    alloc: Allocator,
    kind: []const u8,
    id: []const u8,
    version: []const u8,
    url: []const u8,
    data: []const u8,
) !Value {
    var artifact = util.objAlloc(alloc);
    try util.putStr(&artifact, "kind", kind);
    try util.putStr(&artifact, "id", id);
    try util.putStr(&artifact, "version", version);
    try util.putStr(&artifact, "url", url);
    const digest = try std.fmt.allocPrint(alloc, "{s}", .{util.sha256Hex(data)});
    try util.putStr(&artifact, "sha256", digest);
    try util.putInt(&artifact, "size", @intCast(data.len));
    return artifact;
}

fn makeRuntimeArtifact(
    alloc: Allocator,
    version: []const u8,
    id: []const u8,
    arch: []const u8,
    libc: []const u8,
    url: []const u8,
    data: []const u8,
) !Value {
    var artifact = try makeArtifact(alloc, "runtime", id, version, url, data);
    try util.putStr(&artifact, "targetOs", "linux");
    try util.putStr(&artifact, "targetArch", arch);
    try util.putStr(&artifact, "targetLibc", libc);
    try util.putInt(&artifact, "runtimeApiVersion", SUPPORTED_API_VERSION);
    return artifact;
}

fn makeIndex(
    alloc: Allocator,
    key: *const TestKey,
    artifacts: []const Value,
    schema: i64,
    channel: []const u8,
) ![]u8 {
    var payload = util.objAlloc(alloc);
    try util.putInt(&payload, "schemaVersion", schema);
    try util.putStr(&payload, "publisherKeyId", key.key_id);
    try util.putStr(&payload, "channel", channel);
    var list = util.arrAlloc(alloc);
    for (artifacts) |artifact| try util.append(&list, artifact);
    try util.put(&payload, "artifacts", list);
    const canonical = try util.canonicalAlloc(alloc, payload);
    const signature = try key.pair.sign(canonical, null);
    const sig_hex = std.fmt.bytesToHex(signature.toBytes(), .lower);
    var envelope = util.objAlloc(alloc);
    try util.put(&envelope, "payload", payload);
    try util.putStr(&envelope, "signature", &sig_hex);
    return util.canonicalAlloc(alloc, envelope);
}

/// In-memory stand-in for the HTTPS transport (the reference tests patch
/// `_http_get` the same way). Production always uses the curl path.
const Fixture = struct {
    index: []const u8 = "",
    index_next: ?[]const u8 = null,
    index_calls: usize = 0,
    artifacts: std.StringHashMapUnmanaged([]const u8) = .{},

    fn fetch(
        ctx: *anyopaque,
        alloc: Allocator,
        url: []const u8,
        dest: []const u8,
        max_bytes: u64,
        fail: *Failure,
    ) anyerror!void {
        const self: *Fixture = @ptrCast(@alignCast(ctx));
        const bytes: []const u8 = if (startsWith(url, "https://example.invalid/stable-index.json")) blk: {
            self.index_calls += 1;
            break :blk if (self.index_next) |next| (if (self.index_calls > 1) next else self.index) else self.index;
        } else self.artifacts.get(url) orelse {
            return failf(fail, "no fixture for '{s}'", .{url});
        };
        if (bytes.len > max_bytes) return failf(fail, "response too large", .{});
        try fs.writeAtomic(dest, bytes, 0o600);
        _ = alloc;
    }

    fn activate(self: *Fixture) void {
        test_hook = .{ .ctx = self, .fetch = fetch };
    }

    fn serve(self: *Fixture, alloc: Allocator, url: []const u8, bytes: []const u8) void {
        self.artifacts.put(alloc, url, bytes) catch {};
    }
};

fn deactivateFixture() void {
    test_hook = null;
}

fn makeManager(alloc: Allocator, root: []const u8, key: *const TestKey, fail: *Failure) Manager {
    return .{
        .alloc = alloc,
        .root = root,
        .fail = fail,
        .index_url = "https://example.invalid/stable-index.json",
        .pub_hex = key.pubHex(),
        .key_id = key.key_id,
    };
}

test "release index signature verifies and tampered manifests are rejected" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    _ = util.setScratch(a);
    defer _ = util.setScratch(null);

    const key = TestKey.init(1);
    const payload_data = "runtime-payload-bytes";
    const artifact = try makeRuntimeArtifact(
        a,
        "1.2.0",
        RUNTIME_ID_GNU,
        "x86_64",
        "gnu",
        "https://example.invalid/rill-runtime-1.2.0-linux-x86_64",
        payload_data,
    );
    const index = try makeIndex(a, &key, &.{artifact}, INDEX_SCHEMA_VERSION, "stable");

    var fail = Failure{};
    const payload = try parseReleaseIndex(a, index, key.key_id, key.pubHex(), "stable", &fail);
    try testing.expectEqualStrings("stable", util.getStr(payload, "channel").?);
    try testing.expectEqual(@as(i64, 3), util.getInt(payload, "schemaVersion").?);
    try testing.expectEqual(@as(usize, 1), util.get(payload, "artifacts").?.array.items.len);

    // One flipped byte in the signed payload invalidates the signature.
    const tampered = try a.dupe(u8, index);
    const at = std.mem.indexOf(u8, tampered, "1.2.0").?;
    tampered[at] = '9';
    fail = Failure{};
    try testing.expectError(
        error.RillmlFailure,
        parseReleaseIndex(a, tampered, key.key_id, key.pubHex(), "stable", &fail),
    );
    try testing.expect(std.mem.indexOf(u8, fail.message, "signature") != null);

    // An artifact digest edited after signing is likewise rejected.
    const rehashed = try a.dupe(u8, index);
    const digest_at = std.mem.indexOf(u8, rehashed, "sha256").?;
    rehashed[digest_at + 10] = if (rehashed[digest_at + 10] == 'a') 'b' else 'a';
    fail = Failure{};
    try testing.expectError(
        error.RillmlFailure,
        parseReleaseIndex(a, rehashed, key.key_id, key.pubHex(), "stable", &fail),
    );

    // Untrusted publisher key and key id fail closed.
    const other = TestKey.init(7);
    fail = Failure{};
    try testing.expectError(
        error.RillmlFailure,
        parseReleaseIndex(a, index, key.key_id, other.pubHex(), "stable", &fail),
    );
    try testing.expect(std.mem.indexOf(u8, fail.message, "Ed25519") != null);
    fail = Failure{};
    try testing.expectError(
        error.RillmlFailure,
        parseReleaseIndex(a, index, "someone-else", key.pubHex(), "stable", &fail),
    );
    try testing.expect(std.mem.indexOf(u8, fail.message, "publisherKeyId") != null);

    // An unsupported schema version is not silently accepted.
    const schema4 = try makeIndex(a, &key, &.{artifact}, 4, "stable");
    fail = Failure{};
    try testing.expectError(
        error.RillmlFailure,
        parseReleaseIndex(a, schema4, key.key_id, key.pubHex(), "stable", &fail),
    );
    try testing.expect(std.mem.indexOf(u8, fail.message, "schemaVersion") != null);

    // Wrong channel (candidate index served as stable) is rejected.
    const candidate = try makeIndex(a, &key, &.{artifact}, INDEX_SCHEMA_VERSION, "candidate");
    fail = Failure{};
    try testing.expectError(
        error.RillmlFailure,
        parseReleaseIndex(a, candidate, key.key_id, key.pubHex(), "stable", &fail),
    );
    try testing.expect(std.mem.indexOf(u8, fail.message, "channel") != null);

    // A malformed artifact (bad digest / version / api) is a validation error.
    var broken = util.objAlloc(a);
    try util.putStr(&broken, "kind", "runtime");
    try util.putStr(&broken, "id", RUNTIME_ID_GNU);
    try util.putStr(&broken, "version", "v1.2.0");
    try util.putStr(&broken, "url", "https://example.invalid/x");
    try util.putStr(&broken, "sha256", "AB");
    try util.putInt(&broken, "size", 1);
    fail = Failure{};
    try testing.expectError(error.RillmlFailure, validateArtifactShape(broken, &fail));
    try testing.expect(std.mem.indexOf(u8, fail.message, "sha256") != null);
}

test "runtime artifact selection matches arch, libc and runtime API exactly" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    _ = util.setScratch(a);
    defer _ = util.setScratch(null);

    const key = TestKey.init(2);
    const gnu = try makeRuntimeArtifact(a, "1.2.0", RUNTIME_ID_GNU, "x86_64", "gnu", "https://example.invalid/gnu", "g");
    const musl = try makeRuntimeArtifact(a, "1.2.0", RUNTIME_ID_MUSL, "x86_64", "musl", "https://example.invalid/musl", "m");
    const arm = try makeRuntimeArtifact(a, "1.2.0", RUNTIME_ID_GNU, "aarch64", "gnu", "https://example.invalid/arm", "r");
    const index = try makeIndex(a, &key, &.{ gnu, musl, arm }, INDEX_SCHEMA_VERSION, "stable");

    var fail = Failure{};
    const payload = try parseReleaseIndex(a, index, key.key_id, key.pubHex(), "stable", &fail);
    const selected = try selectRuntimeArtifact(a, payload, "linux", "x86_64", "gnu", SUPPORTED_API_VERSION, "stable", &fail);
    try testing.expectEqualStrings(RUNTIME_ID_GNU, util.getStr(selected, "id").?);
    const selected_musl = try selectRuntimeArtifact(a, payload, "linux", "x86_64", "musl", SUPPORTED_API_VERSION, "stable", &fail);
    try testing.expectEqualStrings(RUNTIME_ID_MUSL, util.getStr(selected_musl, "id").?);
    const selected_arm = try selectRuntimeArtifact(a, payload, "linux", "aarch64", "gnu", SUPPORTED_API_VERSION, "stable", &fail);
    try testing.expectEqualStrings("aarch64", util.getStr(selected_arm, "targetArch").?);

    // Unknown target: fail closed, no fallback to a different ABI.
    fail = Failure{};
    try testing.expectError(
        error.RillmlFailure,
        selectRuntimeArtifact(a, payload, "linux", "riscv64", "gnu", SUPPORTED_API_VERSION, "stable", &fail),
    );
    try testing.expect(std.mem.indexOf(u8, fail.message, "no supported prebuilt rill-runtime") != null);

    // An API-incompatible candidate is rejected, not selected.
    fail = Failure{};
    try testing.expectError(
        error.RillmlFailure,
        selectRuntimeArtifact(a, payload, "linux", "x86_64", "gnu", 3, "stable", &fail),
    );

    // A mislabelled index (gnu id, musl targetLibc) never cross-selects.
    const mislabelled = try makeRuntimeArtifact(a, "1.2.0", RUNTIME_ID_GNU, "armv7", "musl", "https://example.invalid/bad", "x");
    const mislabelled_index = try makeIndex(a, &key, &.{mislabelled}, INDEX_SCHEMA_VERSION, "stable");
    const mislabelled_payload = try parseReleaseIndex(a, mislabelled_index, key.key_id, key.pubHex(), "stable", &fail);
    fail = Failure{};
    try testing.expectError(
        error.RillmlFailure,
        selectRuntimeArtifact(a, mislabelled_payload, "linux", "armv7", "gnu", SUPPORTED_API_VERSION, "stable", &fail),
    );

    // Two matching entries are ambiguous, never an arbitrary pick.
    const duplicate = try makeRuntimeArtifact(a, "1.2.1", RUNTIME_ID_GNU, "x86_64", "gnu", "https://example.invalid/dup", "d");
    const duplicate_index = try makeIndex(a, &key, &.{ gnu, duplicate }, INDEX_SCHEMA_VERSION, "stable");
    const duplicate_payload = try parseReleaseIndex(a, duplicate_index, key.key_id, key.pubHex(), "stable", &fail);
    fail = Failure{};
    try testing.expectError(
        error.RillmlFailure,
        selectRuntimeArtifact(a, duplicate_payload, "linux", "x86_64", "gnu", SUPPORTED_API_VERSION, "stable", &fail),
    );
    try testing.expect(std.mem.indexOf(u8, fail.message, "ambiguous") != null);
}

test "stable semver ordering and the no-downgrade guard" {
    try testing.expect(semverParse("1.2.3") != null);
    try testing.expect(semverParse("v1.2.3") == null);
    try testing.expect(semverParse("1.2") == null);
    try testing.expect(semverParse("01.2.3") == null);
    try testing.expect(semverParse("1.2.3-rc1") == null);
    try testing.expect(semverLess(semverParse("1.9.9").?, semverParse("1.10.0").?));
    try testing.expect(semverLess(semverParse("1.5.1").?, semverParse("1.5.2").?));
    try testing.expect(semverEqual(semverParse("2.0.0").?, semverParse("2.0.0").?));
    try testing.expect(!semverLess(semverParse("2.0.0").?, semverParse("2.0.0").?));
}

test "downgrade is refused unless allow_downgrade is explicit" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    _ = util.setScratch(a);
    defer _ = util.setScratch(null);
    var tmp = util.TestTmp.init("rillml-downgrade") catch return error.SkipZigTest;
    defer tmp.deinit();
    const root = tmp.pathBuf();

    const key = TestKey.init(3);
    const host = rillml_state.detectPlatform();
    const old_data = "#!/bin/sh\nexit 0\n";
    const new_data = "#!/bin/sh\n# newer\nexit 0\n";
    const old_url = "https://example.invalid/rill-runtime-1.1.0";
    const new_url = "https://example.invalid/rill-runtime-1.2.0";
    const old_artifact = try makeRuntimeArtifact(a, "1.1.0", RUNTIME_ID_GNU, host.arch, host.libc, old_url, old_data);
    const new_artifact = try makeRuntimeArtifact(a, "1.2.0", RUNTIME_ID_GNU, host.arch, host.libc, new_url, new_data);
    const index_old = try makeIndex(a, &key, &.{old_artifact}, INDEX_SCHEMA_VERSION, "stable");
    const index_new = try makeIndex(a, &key, &.{new_artifact}, INDEX_SCHEMA_VERSION, "stable");

    var fixture = Fixture{ .index = index_new };
    fixture.serve(a, old_url, old_data);
    fixture.serve(a, new_url, new_data);
    fixture.activate();
    defer deactivateFixture();

    var fail = Failure{};
    var m = makeManager(a, root, &key, &fail);
    const installed_new = try installLocked(&m, "lightweight", false);
    try testing.expect(util.getBool(installed_new, "activated").?);
    const installed_status = util.get(installed_new, "status").?;
    try testing.expectEqualStrings("1.2.0", util.getStr(util.get(installed_status, "current").?, "version").?);

    // The pinned index now offers an older runtime: refuse without the flag.
    fixture.index = index_old;
    fail = Failure{};
    try testing.expectError(error.RillmlFailure, installLocked(&m, "lightweight", false));
    try testing.expect(std.mem.indexOf(u8, fail.message, "refusing downgrade") != null);

    // ... and upgrade() refuses as well.
    fail = Failure{};
    try testing.expectError(error.RillmlFailure, upgradeLocked(&m, "lightweight", false));

    // Explicit operator approval performs the downgrade and keeps 1.2.0 as the
    // previous-good rollback.
    const downgraded = try installLocked(&m, "lightweight", true);
    const status = util.get(downgraded, "status").?;
    try testing.expectEqualStrings("1.1.0", util.getStr(util.get(status, "current").?, "version").?);
    try testing.expectEqualStrings("1.2.0", util.getStr(util.get(status, "rollback").?, "version").?);
}

test "tar members are rejected unless they are plain in-tree regular files" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var fail = Failure{};

    // Parent-directory escape.
    var escape = std.array_list.Managed(u8).init(a);
    try appendTarEntry(&escape, "../evil", '0', "boom", 0o755);
    try testing.expectError(error.RillmlFailure, iterateTar(a, escape.items, &fail));
    try testing.expect(std.mem.indexOf(u8, fail.message, "unsafe archive member path") != null);

    // Absolute path.
    var absolute = std.array_list.Managed(u8).init(a);
    try appendTarEntry(&absolute, "/etc/passwd", '0', "x", 0o755);
    fail = Failure{};
    try testing.expectError(error.RillmlFailure, iterateTar(a, absolute.items, &fail));

    // Symlink / device / fifo members are never extracted.
    for ([_]u8{ '2', '3', '4', '6' }) |typeflag| {
        var link = std.array_list.Managed(u8).init(a);
        try appendTarEntry(&link, "rill-runtime", typeflag, "", 0o755);
        fail = Failure{};
        try testing.expectError(error.RillmlFailure, iterateTar(a, link.items, &fail));
        try testing.expect(std.mem.indexOf(u8, fail.message, "unsupported archive member type") != null);
    }

    // A normalized alias of an already seen member is a duplicate.
    var duplicate = std.array_list.Managed(u8).init(a);
    try appendTarEntry(&duplicate, "a/x", '0', "one", 0o755);
    try appendTarEntry(&duplicate, "a/./x", '0', "two", 0o755);
    fail = Failure{};
    try testing.expectError(error.RillmlFailure, iterateTar(a, duplicate.items, &fail));
    try testing.expect(std.mem.indexOf(u8, fail.message, "duplicate archive member") != null);

    // PAX/GNU extension members are refused (they could rewrite paths).
    var pax = std.array_list.Managed(u8).init(a);
    try appendTarEntry(&pax, "PaxHeader", 'x', "16 something", 0o755);
    fail = Failure{};
    try testing.expectError(error.RillmlFailure, iterateTar(a, pax.items, &fail));

    // A valid archive extracts byte-for-byte with a non-writable-safe mode.
    var tmp = util.TestTmp.init("rillml-tar") catch return error.SkipZigTest;
    defer tmp.deinit();
    const dest = try std.fmt.allocPrint(a, "{s}/out", .{tmp.pathBuf()});
    try fs.mkdirp(dest);
    var valid = std.array_list.Managed(u8).init(a);
    try appendTarEntry(&valid, "dist", '5', "", 0o755);
    try appendTarEntry(&valid, "dist/rill-runtime", '0', "#!/bin/sh\nexit 0\n", 0o755);
    fail = Failure{};
    _ = try extractTarSafe(a, dest, valid.items, &fail);
    const extracted = try fs.readFileAlloc(a, try std.fmt.allocPrint(a, "{s}/dist/rill-runtime", .{dest}), 4096);
    try testing.expectEqualStrings("#!/bin/sh\nexit 0\n", extracted);
    const mode = (try fs.statNoFollow(try std.fmt.allocPrint(a, "{s}/dist/rill-runtime", .{dest}))).mode;
    try testing.expect(mode & 0o111 != 0);
    try testing.expect(mode & 0o022 == 0);
}

test "a crashed lifecycle transaction is restored before any new operation" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    _ = util.setScratch(a);
    defer _ = util.setScratch(null);
    var tmp = util.TestTmp.init("rillml-txn") catch return error.SkipZigTest;
    defer tmp.deinit();
    const root = tmp.pathBuf();

    const current_dir = try std.fmt.allocPrint(a, "{s}/current", .{root});
    try fs.mkdirp(current_dir);
    const bin = try std.fmt.allocPrint(a, "{s}/rill-runtime", .{current_dir});
    try fs.writeAtomic(bin, "OLD-BINARY", BIN_MODE);
    const digest = try fs.fileSha256NoFollow(bin);
    var record = util.objAlloc(a);
    try util.putStr(&record, "sha256", &digest);
    try util.putInt(&record, "size", @intCast(try fs.fileSize(bin)));
    var state = util.objAlloc(a);
    try util.putStr(&state, "version", "1.1.0");
    try util.putInt(&state, "runtimeApiVersion", SUPPORTED_API_VERSION);
    try util.put(&state, "currentRecord", record);
    const state_path = try std.fmt.allocPrint(a, "{s}/state.json", .{root});
    try fs.writeJson(a, state_path, state, STATE_MODE);
    try fs.writeAtomic(try std.fmt.allocPrint(a, "{s}/.lifecycle.lock", .{root}), "", STATE_MODE);

    // A prepared (uncommitted) transaction with the previous-good snapshots.
    const txn = try std.fmt.allocPrint(a, "{s}/.txn-crash", .{root});
    try fs.mkdirp(txn);
    try fs.copyFile(bin, try std.fmt.allocPrint(a, "{s}/current", .{txn}), 0o600);
    try fs.copyFile(state_path, try std.fmt.allocPrint(a, "{s}/state", .{txn}), 0o600);
    var journal = util.objAlloc(a);
    try util.putStr(&journal, "status", "prepared");
    try util.putBool(&journal, "current", true);
    try util.putBool(&journal, "rollback", false);
    try util.putBool(&journal, "state", true);
    try fs.writeJson(a, try std.fmt.allocPrint(a, "{s}/journal.json", .{txn}), journal, 0o600);

    // Crash damage: half-written binary plus a bogus state document.
    try fs.writeAtomic(bin, "BROKEN", BIN_MODE);
    var broken = util.objAlloc(a);
    try util.putStr(&broken, "version", "9.9.9");
    try fs.writeJson(a, state_path, broken, STATE_MODE);

    var fail = Failure{};
    var m = Manager{ .alloc = a, .root = root, .fail = &fail };
    const pending_status = try m.statusValue();
    try testing.expect(!util.getBool(pending_status, "available").?);
    try testing.expectEqualStrings("recovery-required", util.getStr(pending_status, "unavailableReason").?);

    try recoverTransactions(&m);
    try testing.expectEqualStrings("OLD-BINARY", try fs.readFileAlloc(a, bin, 4096));
    try testing.expect(!fs.exists(txn));

    const restored = try m.statusValue();
    try testing.expect(util.getBool(restored, "available").?);
    try testing.expectEqualStrings("1.1.0", util.getStr(util.get(restored, "current").?, "version").?);
    try testing.expect(util.get(restored, "unavailableReason").? == .null);

    // A committed journal is simply discarded, never replayed over `current/`.
    const committed_dir = try std.fmt.allocPrint(a, "{s}/.txn-done", .{root});
    try fs.mkdirp(committed_dir);
    var committed = util.objAlloc(a);
    try util.putStr(&committed, "status", "committed");
    try util.putBool(&committed, "current", false);
    try util.putBool(&committed, "rollback", false);
    try util.putBool(&committed, "state", false);
    try fs.writeJson(a, try std.fmt.allocPrint(a, "{s}/journal.json", .{committed_dir}), committed, 0o600);
    try recoverTransactions(&m);
    try testing.expect(!fs.exists(committed_dir));
    try testing.expectEqualStrings("OLD-BINARY", try fs.readFileAlloc(a, bin, 4096));
}

test "status reports the documented structure with and without an install" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    _ = util.setScratch(a);
    defer _ = util.setScratch(null);
    var tmp = util.TestTmp.init("rillml-status") catch return error.SkipZigTest;
    defer tmp.deinit();
    const root = try std.fmt.allocPrint(a, "{s}/root", .{tmp.pathBuf()});
    try fs.mkdirp(root);

    var fail = Failure{};
    var m = Manager{ .alloc = a, .root = root, .fail = &fail };
    var status = try m.status();
    try testing.expectEqual(@as(i64, 1), util.getInt(status, "schemaVersion").?);
    try testing.expect(util.getBool(status, "supported").?);
    try testing.expect(!util.getBool(status, "available").?);
    try testing.expectEqualStrings("stable", util.getStr(status, "channel").?);
    try testing.expectEqual(SUPPORTED_API_VERSION, util.getInt(status, "requiredApiVersion").?);
    const platform_info = util.get(status, "platform").?;
    try testing.expect(util.isObj(platform_info));
    try testing.expectEqualStrings("linux", util.getStr(platform_info, "os").?);
    try testing.expect(util.get(status, "current").? == .null);
    try testing.expect(util.get(status, "rollback").? == .null);
    try testing.expect(util.get(status, "unavailableReason").? == .null);

    // With an installed, verified generation the current block is populated.
    const current_dir = try std.fmt.allocPrint(a, "{s}/current", .{root});
    try fs.mkdirp(current_dir);
    const bin = try std.fmt.allocPrint(a, "{s}/rill-runtime", .{current_dir});
    try fs.writeAtomic(bin, "#!/bin/sh\nexit 0\n", BIN_MODE);
    const digest = try fs.fileSha256NoFollow(bin);
    var record = util.objAlloc(a);
    try util.putStr(&record, "sha256", &digest);
    try util.putInt(&record, "size", @intCast(try fs.fileSize(bin)));
    var state = util.objAlloc(a);
    try util.putStr(&state, "version", "1.5.3");
    try util.putStr(&state, "artifactId", RUNTIME_ID_GNU);
    try util.putInt(&state, "runtimeApiVersion", SUPPORTED_API_VERSION);
    try util.putInt(&state, "activatedAtEpochSeconds", 1700000000);
    try util.put(&state, "currentRecord", record);
    try fs.writeJson(a, try std.fmt.allocPrint(a, "{s}/state.json", .{root}), state, STATE_MODE);
    try fs.writeAtomic(try std.fmt.allocPrint(a, "{s}/.lifecycle.lock", .{root}), "", STATE_MODE);

    status = try m.status();
    try testing.expect(util.getBool(status, "available").?);
    const current = util.get(status, "current").?;
    try testing.expectEqualStrings("1.5.3", util.getStr(current, "version").?);
    try testing.expectEqualStrings(RUNTIME_ID_GNU, util.getStr(current, "artifactId").?);
    try testing.expectEqualStrings(bin, util.getStr(current, "path").?);
    try testing.expectEqual(@as(i64, 1700000000), util.getInt(current, "activatedAtEpochSeconds").?);
    try testing.expect(util.get(current, "probe").? == .null);
    try testing.expect(util.get(status, "rollback").? == .null);

    // A byte change to the installed binary is no longer "available".
    try fs.writeAtomic(bin, "#!/bin/sh\n# drift\nexit 0\n", BIN_MODE);
    status = try m.status();
    try testing.expect(!util.getBool(status, "available").?);
    try testing.expectEqualStrings("unverified-current", util.getStr(status, "unavailableReason").?);
}

test "install, upgrade, reinstall and rollback keep a verified previous-good" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    _ = util.setScratch(a);
    defer _ = util.setScratch(null);
    var tmp = util.TestTmp.init("rillml-lifecycle") catch return error.SkipZigTest;
    defer tmp.deinit();
    const root = tmp.pathBuf();

    const key = TestKey.init(4);
    const host = rillml_state.detectPlatform();
    const arch = host.arch;
    const libc = host.libc;
    const data_1 = "#!/bin/sh\nexit 0\n";
    const data_2 = "#!/bin/sh\n# second generation\nexit 0\n";
    const url_1 = "https://example.invalid/rill-runtime-1.1.0-linux";
    const url_2 = "https://example.invalid/rill-runtime-1.2.0-linux";
    const artifact_1 = try makeRuntimeArtifact(a, "1.1.0", RUNTIME_ID_GNU, arch, libc, url_1, data_1);
    const artifact_2 = try makeRuntimeArtifact(a, "1.2.0", RUNTIME_ID_GNU, arch, libc, url_2, data_2);
    const index_1 = try makeIndex(a, &key, &.{artifact_1}, INDEX_SCHEMA_VERSION, "stable");
    const index_2 = try makeIndex(a, &key, &.{artifact_2}, INDEX_SCHEMA_VERSION, "stable");

    var fixture = Fixture{ .index = index_1 };
    fixture.serve(a, url_1, data_1);
    fixture.serve(a, url_2, data_2);
    fixture.activate();
    defer deactivateFixture();

    var fail = Failure{};
    var m = makeManager(a, root, &key, &fail);

    // resolve is read-only and mirrors the documented document shape.
    const resolved = try m.resolve();
    try testing.expectEqualStrings("1.1.0", util.getStr(resolved, "version").?);
    try testing.expectEqualStrings("1.1.0", util.getStr(resolved, "selectedReleaseVersion").?);
    try testing.expectEqualStrings("stable", util.getStr(resolved, "channel").?);
    try testing.expectEqualStrings(key.key_id, util.getStr(resolved, "publisherKeyId").?);
    try testing.expect(util.get(resolved, "expectedReleaseVersion").? == .null);
    try testing.expect(!fs.exists(try std.fmt.allocPrint(a, "{s}/state.json", .{root})));

    // First install activates 1.1.0 with no rollback.
    const first = try installLocked(&m, "lightweight", false);
    try testing.expect(util.getBool(first, "activated").?);
    try testing.expectEqualStrings("lightweight", util.getStr(util.get(first, "probe").?, "probe").?);
    var status = util.get(first, "status").?;
    try testing.expect(util.getBool(status, "available").?);
    try testing.expectEqualStrings("1.1.0", util.getStr(util.get(status, "current").?, "version").?);
    try testing.expect(util.get(status, "rollback").? == .null);
    try testing.expectEqualStrings(data_1, try fs.readFileAlloc(a, try std.fmt.allocPrint(a, "{s}/current/rill-runtime", .{root}), 4096));

    // The written state is a non-writable, group-readable document.
    const state_mode = (try fs.statNoFollow(try std.fmt.allocPrint(a, "{s}/state.json", .{root}))).mode;
    try testing.expect(state_mode & 0o022 == 0);
    try testing.expect(state_mode & 0o040 != 0);

    // Second install moves 1.1.0 into rollback and activates 1.2.0.
    fixture.index = index_2;
    const second = try installLocked(&m, "lightweight", false);
    status = util.get(second, "status").?;
    try testing.expectEqualStrings("1.2.0", util.getStr(util.get(status, "current").?, "version").?);
    try testing.expectEqualStrings("1.1.0", util.getStr(util.get(status, "rollback").?, "version").?);
    try testing.expectEqualStrings(data_2, try fs.readFileAlloc(a, try std.fmt.allocPrint(a, "{s}/current/rill-runtime", .{root}), 4096));

    // upgrade() on an already-current index is a no-op, reinstall() reuses it.
    const upgraded = try upgradeLocked(&m, "lightweight", false);
    try testing.expect(!util.getBool(upgraded, "upgraded").?);
    try testing.expectEqualStrings("already-current", util.getStr(upgraded, "reason").?);
    const reinstalled = try runCommand(&m, "reinstall", .{});
    try testing.expect(util.getBool(reinstalled, "reused").?);

    // rollback() restores 1.1.0; the rollback slot is consumed by the restore
    // (the previous-good binary became `current`), exactly like the reference.
    const rolled = try runCommand(&m, "rollback", .{});
    try testing.expect(util.getBool(rolled, "rolledBack").?);
    status = util.get(rolled, "status").?;
    try testing.expectEqualStrings("1.1.0", util.getStr(util.get(status, "current").?, "version").?);
    try testing.expect(util.get(status, "rollback").? == .null);
    try testing.expectEqualStrings(data_1, try fs.readFileAlloc(a, try std.fmt.allocPrint(a, "{s}/current/rill-runtime", .{root}), 4096));

    // No `.txn-*` residue is left behind by a successful lifecycle.
    const names = try fs.listNamesStrict(a, root);
    for (names) |name| {
        try testing.expect(!startsWith(name, ".txn-"));
    }
}

test "install fails closed when the artifact digest does not match" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    _ = util.setScratch(a);
    defer _ = util.setScratch(null);
    var tmp = util.TestTmp.init("rillml-digest") catch return error.SkipZigTest;
    defer tmp.deinit();
    const root = tmp.pathBuf();

    const key = TestKey.init(5);
    const host = rillml_state.detectPlatform();
    const good = "#!/bin/sh\nexit 0\n";
    const tampered = "#!/bin/sh\nexit 1\n";
    const url = "https://example.invalid/rill-runtime-1.1.0";
    const artifact = try makeRuntimeArtifact(a, "1.1.0", RUNTIME_ID_GNU, host.arch, host.libc, url, good);
    const index = try makeIndex(a, &key, &.{artifact}, INDEX_SCHEMA_VERSION, "stable");
    var fixture = Fixture{ .index = index };
    fixture.serve(a, url, tampered);
    fixture.activate();
    defer deactivateFixture();

    var fail = Failure{};
    var m = makeManager(a, root, &key, &fail);
    try testing.expectError(error.RillmlFailure, installLocked(&m, "lightweight", false));
    try testing.expect(std.mem.indexOf(u8, fail.message, "SHA-256 mismatch") != null or
        std.mem.indexOf(u8, fail.message, "size or SHA-256 mismatch") != null);
    const status = try m.statusValue();
    try testing.expect(!util.getBool(status, "available").?);
    try testing.expect(!fs.exists(try std.fmt.allocPrint(a, "{s}/current/rill-runtime", .{root})));
}

test "handshake probe speaks the v2 IPC contract and rejects incompatibility" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    _ = util.setScratch(a);
    defer _ = util.setScratch(null);
    var tmp = util.TestTmp.init("rillml-handshake") catch return error.SkipZigTest;
    defer tmp.deinit();
    const root = tmp.pathBuf();

    const script = try std.fmt.allocPrint(a, "{s}/fake-runtime", .{root});
    const body =
        \\#!/bin/sh
        \\read -r request
        \\printf '%s\n' '{"kind":"handshake","requestId":"rillml-probe-handshake","apiVersion":2,"runtimeVersion":"1.2.0","modelPackVersion":"9.0.0","handlerVersion":"8.0.0","modelPackId":"rillml.example.default","handlerId":"rillml.echo.handler","effectiveCapabilities":["generate"]}'
        \\read -r request
        \\printf '%s\n' '{"kind":"health","requestId":"rillml-probe-health","apiVersion":2,"healthy":true}'
        \\
    ;
    try fs.writeAtomic(script, body, 0o750);
    const model_path = try std.fmt.allocPrint(a, "{s}/model.pack", .{root});
    const handler_path = try std.fmt.allocPrint(a, "{s}/handler.pack", .{root});
    try fs.writeAtomic(model_path, "model", 0o640);
    try fs.writeAtomic(handler_path, "handler", 0o640);

    var fail = Failure{};
    var m = Manager{ .alloc = a, .root = root, .fail = &fail };
    const result = try probeRuntime(&m, script, "1.2.0", "9.0.0", "8.0.0", model_path, handler_path);
    try testing.expectEqualStrings("handshake", util.getStr(result, "probe").?);
    try testing.expect(util.getBool(result, "executes").?);
    try testing.expectEqualStrings("1.2.0", util.getStr(result, "runtimeVersion").?);
    try testing.expectEqualStrings("rillml.echo.handler", util.getStr(result, "handlerId").?);
    const checks = util.get(result, "checks").?;
    try testing.expect(util.getBool(checks, "kind").?);
    try testing.expect(util.getBool(checks, "capabilities").?);

    // A version mismatch is an incompatibility, not a silent pass.
    fail = Failure{};
    try testing.expectError(
        error.RillmlFailure,
        probeRuntime(&m, script, "1.3.0", "9.0.0", "8.0.0", model_path, handler_path),
    );
    try testing.expect(std.mem.indexOf(u8, fail.message, "IPC handshake incompatible") != null);

    // An unhealthy runtime fails the health probe.
    const unhealthy = try std.fmt.allocPrint(a, "{s}/unhealthy-runtime", .{root});
    const unhealthy_body =
        \\#!/bin/sh
        \\read -r request
        \\printf '%s\n' '{"kind":"handshake","requestId":"rillml-probe-handshake","apiVersion":2,"runtimeVersion":"1.2.0","modelPackVersion":"9.0.0","handlerVersion":"8.0.0","effectiveCapabilities":["generate"]}'
        \\read -r request
        \\printf '%s\n' '{"kind":"health","requestId":"rillml-probe-health","apiVersion":2,"healthy":false}'
        \\
    ;
    try fs.writeAtomic(unhealthy, unhealthy_body, 0o750);
    fail = Failure{};
    try testing.expectError(
        error.RillmlFailure,
        probeRuntime(&m, unhealthy, null, null, null, model_path, handler_path),
    );
    try testing.expect(std.mem.indexOf(u8, fail.message, "health probe failed") != null);

    // The lightweight probe only accepts a zero exit status.
    const failing = try std.fmt.allocPrint(a, "{s}/failing-runtime", .{root});
    try fs.writeAtomic(failing, "#!/bin/sh\nexit 3\n", 0o750);
    fail = Failure{};
    try testing.expectError(error.RillmlFailure, probeRuntime(&m, failing, null, null, null, null, null));
    try testing.expect(std.mem.indexOf(u8, fail.message, "exited 3") != null);
}

test "artifact URL policy is https-only and never targets localhost" {
    var fail = Failure{};
    try validateHttpsUrl("https://github.com/hello-yunshu/rill-ml/releases/download/v1.5.3/stable-index.json", &fail);
    try testing.expectEqualStrings("", fail.message);

    const rejected = [_][]const u8{
        "http://example.invalid/artifact",
        "file:///etc/passwd",
        "ftp://example.invalid/artifact",
        "data:text/plain,hi",
        "https://user:pass@example.invalid/artifact",
        "https://example.invalid/artifact#frag",
        "https://localhost/artifact",
        "https://127.0.0.1/artifact",
        "https://[::1]/artifact",
        "https:///artifact",
        "",
    };
    for (rejected) |url| {
        fail = Failure{};
        try testing.expectError(error.RillmlFailure, validateHttpsUrl(url, &fail));
        try testing.expect(fail.message.len > 0);
    }
}

test "dispatch requires root and rejects unknown commands" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    _ = util.setScratch(a);
    defer _ = util.setScratch(null);

    try testing.expect(isSupportedCommand("status"));
    try testing.expect(isSupportedCommand("rollback"));
    try testing.expect(!isSupportedCommand("serve"));
    try testing.expect(!isSupportedCommand(""));

    // The documented command surface is enforced before anything is touched.
    var fail = Failure{};
    var m = Manager{ .alloc = a, .root = "/nonexistent-rillml-root", .fail = &fail };
    try testing.expectError(error.RillmlFailure, runCommand(&m, "serve", .{}));
    try testing.expect(std.mem.indexOf(u8, fail.message, "unsupported rillml command: serve") != null);

    // The root gate precedes every lifecycle action, so the dispatch entrypoint
    // fails closed for an unprivileged caller (and rejects unknown commands
    // once it is privileged).
    fail = Failure{};
    if (linux.geteuid() != 0) {
        try testing.expectError(error.RillmlFailure, dispatch(a, "/tmp/rillml-root", "status", .{}, &fail));
        try testing.expectEqualStrings("rootRequired", fail.code);
        try testing.expectEqualStrings("rillml lifecycle operations require root", fail.message);
    } else {
        try testing.expectError(error.RillmlFailure, dispatch(a, "/tmp/rillml-root", "nonsense", .{}, &fail));
        try testing.expectEqualStrings("unsupportedCommand", fail.code);
    }
}

test "provenance pins the expected release version or reports none" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    _ = util.setScratch(a);
    defer _ = util.setScratch(null);
    var tmp = util.TestTmp.init("rillml-prov") catch return error.SkipZigTest;
    defer tmp.deinit();

    const good = try std.fmt.allocPrint(a, "{s}/upstream.json", .{tmp.pathBuf()});
    try fs.writeAtomic(good,
        \\{"rillMl":{"repository":"hello-yunshu/rill-ml","version":"1.5.3"},"schemaVersion":1}
        \\
    , 0o640);
    try testing.expectEqualStrings("1.5.3", releaseVersionFrom(a, good).?);

    // A non-semver pin is ignored rather than silently trusted.
    const bad_version = try std.fmt.allocPrint(a, "{s}/bad-version.json", .{tmp.pathBuf()});
    try fs.writeAtomic(bad_version, "{\"rillMl\":{\"version\":\"latest\"}}\n", 0o640);
    try testing.expect(releaseVersionFrom(a, bad_version) == null);

    // Missing / malformed documents yield null (no expectation).
    try testing.expect(releaseVersionFrom(a, try std.fmt.allocPrint(a, "{s}/absent.json", .{tmp.pathBuf()})) == null);
    const broken = try std.fmt.allocPrint(a, "{s}/broken.json", .{tmp.pathBuf()});
    try fs.writeAtomic(broken, "{not json", 0o640);
    try testing.expect(releaseVersionFrom(a, broken) == null);
}
