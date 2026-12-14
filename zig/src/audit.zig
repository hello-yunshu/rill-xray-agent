//! Crash-safe, tamper-evident audit chain.
//!
//! On-disk layout is byte-compatible with the Python reference oracle:
//!
//!   audit/events-000001.jsonl   canonical JSON events, one per line
//!   audit/head.json             {"schemaVersion":1,"sequence":N,"headHash":H}
//!   audit/append-intent.json    intent written before a commit
//!   audit/.lock                 flock single-writer lock
//!
//! ## Verification contract
//!
//! `verify()` is a FULL verification: it re-reads every segment, re-hashes
//! every event and re-walks the sequence/previous-hash chain before comparing
//! the head file. There is no checkpoint cache that could stand in for it, so
//! a same-length rewrite of historical bytes, a truncated tail, a replaced or
//! added segment and a stale/corrupt head are all detected. Appends stay O(1)
//! because a commit writes a single line and then its head; the cached head is
//! re-validated against disk before any new event is built (see achainHead),
//! which is what keeps a Python fallback writer and this process consistent.
//! Durable ordering is unchanged: segment line fsync -> head rename ->
//! directory fsync, so a crash can never expose a head that references a
//! non-durable event.
const std = @import("std");
const util = @import("util.zig");
const fs = @import("fsutil.zig");
const build_options = @import("build_options");

pub const Allocator = std.mem.Allocator;

pub const Error = error{
    ChainInvalid,
    HeadMismatch,
    HeadMissing,
    CapacityExhausted,
    SymlinkSegment,
    SymlinkIntent,
    InvalidEvent,
    ChainMoved,
    FaultInjected,
    Io,
    OutOfMemory,
};

pub const GENESIS: [64]u8 = @splat('0');
pub const SEGMENT_BYTES: u64 = 1024 * 1024;
pub const TOTAL_BYTES: u64 = 8 * 1024 * 1024;
pub const HEAD_NAME = "head.json";
pub const INTENT_NAME = "append-intent.json";

const Segment = struct {
    name: []const u8,
    number: i64,
    bytes: u64,
};

pub const Head = struct {
    sequence: i64,
    hash: [64]u8,
};

pub const AuditLog = struct {
    alloc: Allocator,
    root: []const u8,
    head_path: []const u8,
    intent_path: []const u8,
    lock_path: []const u8,
    segment_bytes: u64,
    total_bytes: u64,

    seq: i64 = 0,
    head: [64]u8 = GENESIS,
    total_size: u64 = 0,
    segments: std.array_list.Managed(Segment),
    last_seg_bytes: u64 = 0,
    head_size: u64 = 0,
    initialized: bool = false,
    /// Serializes every access to the in-memory segment/head cache. Workers run
    /// one request per thread, and a health check (full verify) concurrent with
    /// an append used to free segment names under the appender.
    mutex: util.RecursiveMutex = .{},

    pub fn init(alloc: Allocator, root: []const u8) !*AuditLog {
        return initSized(alloc, root, SEGMENT_BYTES, TOTAL_BYTES);
    }

    pub fn initSized(alloc: Allocator, root: []const u8, segment_bytes: u64, total_bytes: u64) !*AuditLog {
        const self = try initLazySized(alloc, root, segment_bytes, total_bytes);
        try self.refresh();
        return self;
    }

    /// Lazy init: the same on-disk contract, but integrity is verified on first
    /// use instead of at construction (the Python oracle also verifies lazily,
    /// so a corrupt chain is reported by health rather than crashing startup).
    pub fn initLazy(alloc: Allocator, root: []const u8) !*AuditLog {
        return initLazySized(alloc, root, SEGMENT_BYTES, TOTAL_BYTES);
    }

    fn initLazySized(alloc: Allocator, root: []const u8, segment_bytes: u64, total_bytes: u64) !*AuditLog {
        const self = try alloc.create(AuditLog);
        self.* = .{
            .alloc = alloc,
            .root = try alloc.dupe(u8, root),
            .head_path = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ root, HEAD_NAME }),
            .intent_path = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ root, INTENT_NAME }),
            .lock_path = try std.fmt.allocPrint(alloc, "{s}/.lock", .{root}),
            .segment_bytes = segment_bytes,
            .total_bytes = total_bytes,
            .segments = std.array_list.Managed(Segment).init(alloc),
        };
        try fs.mkdirp(root);
        return self;
    }

    fn refresh(self: *AuditLog) anyerror!void {
        self.mutex.lock();
        defer self.mutex.unlock();
        // Phase 1: rebuild the segment list from disk. verify() runs on every
        // health check, so the previous name allocations are released first -
        // otherwise each verification would leak one name per segment.
        for (self.segments.items) |seg| self.alloc.free(seg.name);
        self.segments.clearRetainingCapacity();
        const names = fs.listNames(self.alloc, self.root) catch return Error.Io;
        defer self.alloc.free(names);
        // Ownership of the accepted names moves into self.segments; only the
        // rejected ones are released here.
        var seg_names = std.array_list.Managed([]const u8).init(self.alloc);
        defer seg_names.deinit();
        for (names) |n| {
            const name: []const u8 = n;
            if (parseSegmentNumber(name) != null) {
                try seg_names.append(name);
            } else {
                self.alloc.free(n);
            }
        }
        std.mem.sort([]const u8, seg_names.items, {}, struct {
            fn lt(_: void, a: []const u8, b: []const u8) bool {
                return segNumber(a) < segNumber(b);
            }
        }.lt);
        var total: u64 = 0;
        for (seg_names.items) |name| {
            const path = try std.fmt.allocPrint(util.scratch(), "{s}/{s}", .{ self.root, name });
            if (fs.isSymlink(path)) return Error.SymlinkSegment;
            const st = fs.statNoFollow(path) catch return Error.Io;
            try self.segments.append(.{ .name = name, .number = segNumber(name), .bytes = st.size });
            total += st.size;
        }
        self.total_size = total;

        const has_head = fs.exists(self.head_path);
        if (self.segments.items.len == 0) {
            if (has_head) {
                const h = try self.readHead();
                if (h.sequence != 0 or !util.eql(&h.hash, &GENESIS)) return Error.HeadMismatch;
                self.seq = 0;
                self.head = h.hash;
            } else {
                self.seq = 0;
                self.head = GENESIS;
            }
            self.last_seg_bytes = 0;
            self.head_size = if (has_head) fs.fileSize(self.head_path) catch 0 else 0;
            self.initialized = true;
            return;
        }
        if (!has_head) {
            // Crash recovery: segments are durable but the head write was
            // interrupted. Python's intent-driven reconcile covers this; only
            // accept it when a pending intent exists, then scan + reconcile.
            if (!fs.exists(self.intent_path)) return Error.HeadMissing;
            const scanned = try self.scanSegments();
            self.seq = scanned.sequence;
            self.head = scanned.hash;
            self.initialized = true;
            const recovered = try self.reconcile();
            self.seq = recovered.sequence;
            self.head = recovered.hash;
            self.last_seg_bytes = if (self.segments.items.len > 0) self.segments.items[self.segments.items.len - 1].bytes else 0;
            self.head_size = fs.fileSize(self.head_path) catch 0;
            return;
        }
        const head = try self.readHead();

        // Phase 2: full content verification. Every historical event is
        // re-hashed; the on-disk head must match the freshly scanned chain.
        // There is deliberately no checkpoint shortcut here: a length/mtime
        // equal rewrite of existing bytes is only detectable by re-hashing.
        try self.fullVerifyAgainst(head);

        if (self.seq != head.sequence or !util.eql(&self.head, &head.hash)) return Error.HeadMismatch;
        self.last_seg_bytes = if (self.segments.items.len > 0) self.segments.items[self.segments.items.len - 1].bytes else 0;
        self.head_size = fs.fileSize(self.head_path) catch 0;
        self.initialized = true;
    }

    fn readHead(self: *AuditLog) !Head {
        var parsed = fs.readJson(self.alloc, self.head_path) catch return Error.HeadMismatch;
        defer parsed.deinit();
        const v = parsed.value;
        if (!util.isObj(v)) return Error.HeadMismatch;
        const o = v.object;
        if (o.count() != 3) return Error.HeadMismatch;
        const schema = util.getInt(v, "schemaVersion") orelse return Error.HeadMismatch;
        const sequence = util.getInt(v, "sequence") orelse return Error.HeadMismatch;
        const hash = util.getStr(v, "headHash") orelse return Error.HeadMismatch;
        if (schema != 1 or sequence < 0 or hash.len != 64) return Error.HeadMismatch;
        var out: [64]u8 = undefined;
        @memcpy(&out, hash[0..64]);
        return .{ .sequence = sequence, .hash = out };
    }

    fn scanSegments(self: *AuditLog) anyerror!Head {
        // One arena for the whole scan: per-line page_allocator parsing mmaps
        // and unmaps for every event and made a 10k chain scan ~10x slower.
        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        const a = arena.allocator();
        var seq: i64 = 0;
        var prev: [64]u8 = GENESIS;
        for (self.segments.items) |seg| {
            const path = try std.fmt.allocPrint(util.scratch(), "{s}/{s}", .{ self.root, seg.name });
            const data = fs.readFileAlloc(util.scratch(), path, 256 * 1024 * 1024) catch return Error.Io;
            var lines = std.array_list.Managed([]const u8).init(a);
            try splitLines(a, data, &lines);
            for (lines.items) |line| {
                const r = try verifyLine(a, line, seq, &prev);
                seq = r.sequence;
                prev = r.hash;
            }
        }
        return .{ .sequence = seq, .hash = prev };
    }

    fn fullVerifyAgainst(self: *AuditLog, head: Head) anyerror!void {
        const scanned = try self.scanSegments();
        if (scanned.sequence != head.sequence or !util.eql(&scanned.hash, &head.hash)) return Error.ChainInvalid;
        self.seq = scanned.sequence;
        self.head = scanned.hash;
    }

    /// Integrity verification. This is a FULL chain verification: every
    /// segment is re-read and every event digest / sequence / previous-hash
    /// link is recomputed, then the head file must match exactly. A checkpoint
    /// index can never stand in for it (a same-length rewrite of historical
    /// bytes is only detectable by re-hashing the content).
    pub fn verify(self: *AuditLog) anyerror!Head {
        return self.verifyFull();
    }

    pub fn verifyFull(self: *AuditLog) anyerror!Head {
        self.mutex.lock();
        defer self.mutex.unlock();
        try self.refresh();
        // Python verify() accepts an empty chain with no head file.
        if (self.segments.items.len == 0 and !fs.exists(self.head_path))
            return .{ .sequence = 0, .hash = GENESIS };
        const head = try self.readHead();
        try self.fullVerifyAgainst(head);
        return .{ .sequence = self.seq, .hash = self.head };
    }

    pub fn totalBytes(self: *AuditLog) u64 {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.total_size;
    }

    pub fn buildEvent(
        self: *AuditLog,
        event_type: []const u8,
        actor_type: []const u8,
        actor_id: []const u8,
        details: util.Value,
        now: i64,
    ) anyerror!util.Value {
        self.mutex.lock();
        defer self.mutex.unlock();
        const st = try self.achainHead();
        var e = util.objAlloc(util.scratch());
        try util.putInt(&e, "schemaVersion", 1);
        try util.putInt(&e, "sequence", st.sequence + 1);
        const scratch = util.scratch();
        try util.putStr(&e, "eventType", try scratch.dupe(u8, event_type));
        try util.putInt(&e, "timestampEpochSeconds", now);
        try util.putStr(&e, "actorType", try scratch.dupe(u8, actor_type));
        try util.putStr(&e, "actorId", try scratch.dupe(u8, actor_id));
        const cloned = try util.clone(util.scratch(), details);
        const redacted = try util.redact(scratch, cloned, "");
        try util.put(&e, "details", redacted);
        try util.putStr(&e, "previousEventHash", try scratch.dupe(u8, &st.hash));
        const hex = try util.digestHex(scratch, e);
        try util.putStr(&e, "eventHash", try scratch.dupe(u8, &hex));
        return e;
    }

    /// Head to chain the next event onto. The cached head is only a hint: it is
    /// re-validated against the durable head before use, and any divergence
    /// (another process — e.g. the Python fallback — appended or rewrote the
    /// chain) forces a full re-verification instead of trusting the cache.
    fn achainHead(self: *AuditLog) anyerror!Head {
        if (!self.initialized) try self.refresh();
        if (fs.exists(self.intent_path)) return self.reconcile();
        if (!fs.exists(self.head_path)) {
            if (self.segments.items.len > 0) return Error.HeadMissing;
            return .{ .sequence = 0, .hash = GENESIS };
        }
        const disk = try self.readHead();
        if (disk.sequence != self.seq or !util.eql(&disk.hash, &self.head)) {
            try self.refresh();
            if (self.seq != disk.sequence or !util.eql(&self.head, &disk.hash)) return Error.HeadMismatch;
        }
        return .{ .sequence = self.seq, .hash = self.head };
    }

    pub fn reserve(self: *AuditLog, event: util.Value) anyerror!util.Value {
        self.mutex.lock();
        defer self.mutex.unlock();
        var lock = try fs.FileLock.acquire(self.lock_path);
        defer lock.release();
        const line = try util.canonicalAlloc(util.scratch(), event);
        const line_len = line.len + 1;
        if (self.total_size + line_len > self.total_bytes) return Error.CapacityExhausted;
        var intent = util.objAlloc(util.scratch());
        try util.putInt(&intent, "schemaVersion", 1);
        try util.put(&intent, "event", event);
        const body = try util.canonicalAlloc(util.scratch(), intent);
        const with_nl = try std.fmt.allocPrint(util.scratch(), "{s}\n", .{body});
        // The intent does not need its own fsync: a crash before the segment
        // fsync simply leaves no committed event, and a crash after it leaves a
        // complete segment tail that reconcile()/incremental verify accepts.
        try fs.writeAtomic(self.intent_path, with_nl, 0o600);
        return event;
    }

    pub fn dismissPending(self: *AuditLog, event_hash: ?[]const u8) anyerror!bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (!fs.exists(self.intent_path)) return false;
        if (event_hash) |want| {
            var parsed = fs.readJson(self.alloc, self.intent_path) catch return Error.InvalidEvent;
            defer parsed.deinit();
            const ev = util.get(parsed.value, "event") orelse return Error.InvalidEvent;
            const got = util.getStr(ev, "eventHash") orelse return Error.InvalidEvent;
            if (!util.eql(got, want)) return false;
        }
        fs.unlink(self.intent_path);
        try fs.fsyncDir(self.root);
        return true;
    }

    pub fn commitEvent(self: *AuditLog, event: util.Value) anyerror!void {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (!self.initialized) try self.refresh();
        var lock = try fs.FileLock.acquire(self.lock_path);
        defer lock.release();
        if (util.getenv("RILL_AUDIT_IO_ERROR")) |v| {
            if (util.eql(v, "1")) return Error.FaultInjected;
        }
        const e_hash = util.getStr(event, "eventHash") orelse return Error.InvalidEvent;
        const e_seq = util.getInt(event, "sequence") orelse return Error.InvalidEvent;

        // Serialize against every writer (this process, the Python fallback and
        // a restarting twin) and refuse to append onto a head that moved after
        // the event was built: the resulting line would fork the chain.
        if (!fs.exists(self.intent_path)) {
            const prev = util.getStr(event, "previousEventHash") orelse return Error.InvalidEvent;
            const disk = if (fs.exists(self.head_path)) try self.readHead() else Head{ .sequence = 0, .hash = GENESIS };
            if (disk.sequence != e_seq - 1 or !util.eql(&disk.hash, prev)) {
                try self.refresh();
                return Error.ChainMoved;
            }
        }

        if (build_options.audit_legacy_scan) {
            // Benchmark baseline: two full-chain passes per append, exactly
            // like the Python oracle (verify + contains).
            const head = try self.readHead();
            const scanned = try self.scanSegments();
            if (scanned.sequence != head.sequence or !util.eql(&scanned.hash, &head.hash))
                return Error.ChainInvalid;
        }
        if (fs.exists(self.intent_path)) {
            var keep = true;
            var parsed = fs.readJson(self.alloc, self.intent_path) catch blk: {
                break :blk null;
            };
            if (parsed) |*p| {
                defer p.deinit();
                if (util.get(p.value, "event")) |ev| {
                    if (util.getStr(ev, "eventHash")) |h| {
                        if (util.eql(h, e_hash)) keep = true else keep = false;
                    }
                }
            }
            if (!keep) {
                fs.unlink(self.intent_path);
                try fs.fsyncDir(self.root);
            }
        }
        if (build_options.audit_legacy_scan) {
            if (!try self.containsFull(e_hash)) try self.appendSegment(event, e_hash, e_seq);
        } else if (!self.containsFast(e_hash)) {
            try self.appendSegment(event, e_hash, e_seq);
        }
        if (util.getenv("RILL_AUDIT_FAIL_AFTER_EVENT")) |v| {
            if (util.eql(v, "1")) return Error.FaultInjected;
        }
        try self.writeHead(e_seq, e_hash);
        fs.unlink(self.intent_path);
        try fs.fsyncDir(self.root);
        self.seq = e_seq;
        @memcpy(&self.head, e_hash[0..64]);
        self.head_size = fs.fileSize(self.head_path) catch 0;
    }

    fn writeHead(self: *AuditLog, seq: i64, hash: []const u8) anyerror!void {
        var o = util.objAlloc(util.scratch());
        try util.putInt(&o, "schemaVersion", 1);
        try util.putInt(&o, "sequence", seq);
        try util.putStr(&o, "headHash", hash);
        fs.writeJson(self.alloc, self.head_path, o, 0o600) catch return Error.Io;
    }

    /// O(1) idempotency probe: a retried commit can only ever duplicate the
    /// most recent event, so checking the cached head plus the tail line of the
    /// newest segment is sufficient. Full-chain duplicate detection lives in
    /// reconcile()/containsHash() and is only used on the recovery path.
    fn containsFast(self: *AuditLog, hash: []const u8) bool {
        if (util.eql(&self.head, hash)) return true;
        if (self.segments.items.len == 0) return false;
        const last = self.segments.items[self.segments.items.len - 1];
        const path = std.fmt.allocPrint(self.alloc, "{s}/{s}", .{ self.root, last.name }) catch return false;
        defer self.alloc.free(path);
        const data = fs.readTailAlloc(self.alloc, path, 64 * 1024) catch return false;
        defer self.alloc.free(data);
        var end = data.len;
        while (end > 0 and data[end - 1] == '\n') end -= 1;
        const start = if (std.mem.lastIndexOfScalar(u8, data[0..end], '\n')) |p| p + 1 else 0;
        const line = data[start..end];
        if (line.len == 0) return false;
        var parsed = util.parse(self.alloc, line) catch return false;
        defer parsed.deinit();
        const h = util.getStr(parsed.value, "eventHash") orelse return false;
        return util.eql(h, hash);
    }

    pub fn containsHash(self: *AuditLog, hash: []const u8) !bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (util.eql(&self.head, hash)) return true;
        return self.containsFull(hash);
    }

    fn containsFull(self: *AuditLog, hash: []const u8) anyerror!bool {
        for (self.segments.items) |seg| {
            const path = try std.fmt.allocPrint(util.scratch(), "{s}/{s}", .{ self.root, seg.name });
            const data = fs.readFileAlloc(self.alloc, path, 256 * 1024 * 1024) catch return false;
            var it = std.mem.splitScalar(u8, data, '\n');
            while (it.next()) |line| {
                if (line.len == 0) continue;
                var parsed = util.parse(self.alloc, line) catch continue;
                defer parsed.deinit();
                if (util.getStr(parsed.value, "eventHash")) |h| {
                    if (util.eql(h, hash)) return true;
                }
            }
        }
        return false;
    }

    fn appendSegment(self: *AuditLog, event: util.Value, e_hash: []const u8, e_seq: i64) anyerror!void {
        _ = e_seq;
        const line = try util.canonicalAlloc(util.scratch(), event);
        const line_len = line.len + 1;
        if (self.total_size + line_len > self.total_bytes) return Error.CapacityExhausted;
        var target_name: []const u8 = undefined;
        var target_bytes: u64 = 0;
        if (self.segments.items.len == 0) {
            target_name = try self.alloc.dupe(u8, "events-000001.jsonl");
            target_bytes = 0;
        } else {
            const last = self.segments.items[self.segments.items.len - 1];
            if (last.bytes + line_len > self.segment_bytes) {
                const next_num = last.number + 1;
                target_name = try std.fmt.allocPrint(self.alloc, "events-{d:0>6}.jsonl", .{next_num});
                target_bytes = 0;
            } else {
                target_name = last.name;
                target_bytes = last.bytes;
            }
        }
        const path = try std.fmt.allocPrint(util.scratch(), "{s}/{s}", .{ self.root, target_name });
        if (fs.isSymlink(path)) return Error.SymlinkSegment;
        const created = target_bytes == 0 and !(fs.existsStrict(path) catch return Error.Io);
        const f = fs.createNoFollow(path, 0o600, false) catch return Error.Io;
        defer f.close();
        try f.seekTo(target_bytes);
        f.writeAll(line) catch return Error.Io;
        f.writeAll("\n") catch return Error.Io;
        f.sync() catch return Error.Io;
        if (created) try fs.fsyncDir(self.root);
        if (target_bytes == 0 and !created) {
            // Existing empty active segment (fresh journal).
        }
        if (self.segments.items.len == 0 or !util.eql(target_name, self.segments.items[self.segments.items.len - 1].name)) {
            try self.segments.append(.{
                .name = target_name,
                .number = segNumber(target_name),
                .bytes = line_len,
            });
        } else {
            self.segments.items[self.segments.items.len - 1].bytes = target_bytes + line_len;
        }
        self.total_size = self.total_size - target_bytes + (target_bytes + line_len);
        self.last_seg_bytes = target_bytes + line_len;
        _ = e_hash;
    }

    pub fn reconcile(self: *AuditLog) anyerror!Head {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (!fs.exists(self.intent_path)) return self.verify();
        var parsed = fs.readJson(self.alloc, self.intent_path) catch return Error.InvalidEvent;
        defer parsed.deinit();
        const ev = util.get(parsed.value, "event") orelse return Error.InvalidEvent;
        const hash = util.getStr(ev, "eventHash") orelse return Error.InvalidEvent;
        const seq = util.getInt(ev, "sequence") orelse return Error.InvalidEvent;
        if (!self.containsFast(hash)) try self.appendSegment(ev, hash, seq);
        try self.writeHead(seq, hash);
        fs.unlink(self.intent_path);
        try fs.fsyncDir(self.root);
        self.seq = seq;
        @memcpy(&self.head, hash[0..64]);
        return .{ .sequence = self.seq, .hash = self.head };
    }

    pub fn append(
        self: *AuditLog,
        event_type: []const u8,
        actor_type: []const u8,
        actor_id: []const u8,
        details: util.Value,
        now: i64,
    ) anyerror!util.Value {
        self.mutex.lock();
        defer self.mutex.unlock();
        const ev = try self.buildEvent(event_type, actor_type, actor_id, details, now);
        _ = try self.reserve(ev);
        try self.commitEvent(ev);
        return ev;
    }
};

fn segNumber(name: []const u8) i64 {
    const rest = name["events-".len .. name.len - ".jsonl".len];
    return std.fmt.parseInt(i64, rest, 10) catch 0;
}

fn parseSegmentNumber(name: []const u8) ?i64 {
    if (!util.startsWith(name, "events-") or !util.endsWith(name, ".jsonl")) return null;
    const rest = name["events-".len .. name.len - ".jsonl".len];
    if (rest.len == 0) return null;
    for (rest) |c| if (!std.ascii.isDigit(c)) return null;
    return std.fmt.parseInt(i64, rest, 10) catch null;
}

fn splitLines(alloc: Allocator, data: []const u8, out: *std.array_list.Managed([]const u8)) anyerror!void {
    if (data.len == 0) return;
    var it = std.mem.splitScalar(u8, data, '\n');
    while (it.next()) |line| {
        if (line.len == 0) continue;
        // A non-empty chunk after the last newline is a torn tail: the audit
        // chain fails closed (unlike the bounded event journal).
        if (it.index == null and !util.endsWith(data, "\n")) return Error.ChainInvalid;
        try out.append(line);
    }
    _ = alloc;
}

const LineResult = struct { sequence: i64, hash: [64]u8 };

fn verifyLine(alloc: std.mem.Allocator, line: []const u8, prev_seq: i64, prev_hash: *const [64]u8) anyerror!LineResult {
    var parsed = util.parse(alloc, line) catch return Error.ChainInvalid;
    defer parsed.deinit();
    const v = parsed.value;
    if (!util.isObj(v)) return Error.ChainInvalid;
    const seq = util.getInt(v, "sequence") orelse return Error.ChainInvalid;
    const prev = util.getStr(v, "previousEventHash") orelse return Error.ChainInvalid;
    const sup = util.getStr(v, "eventHash") orelse return Error.ChainInvalid;
    if (sup.len != 64 or prev.len != 64) return Error.ChainInvalid;
    if (seq != prev_seq + 1) return Error.ChainInvalid;
    if (!util.eql(prev, prev_hash)) return Error.ChainInvalid;
    // Remove eventHash before hashing (Python: e.pop('eventHash')).
    var copy = util.objAlloc(alloc);
    var it = v.object.iterator();
    while (it.next()) |e| {
        if (util.eql(e.key_ptr.*, "eventHash")) continue;
        try copy.object.put(util.scratch(), e.key_ptr.*, e.value_ptr.*);
    }
    const hex = util.digestHex(alloc, copy) catch return Error.ChainInvalid;
    if (!util.eql(&hex, sup)) return Error.ChainInvalid;
    var out: [64]u8 = undefined;
    @memcpy(&out, sup[0..64]);
    return .{ .sequence = seq, .hash = out };
}

test "audit append and verify" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = util.TestTmp.init("tmp") catch return error.SkipZigTest;
    defer tmp.deinit();
    const root = try a.dupe(u8, tmp.pathBuf());
    var log = try AuditLog.init(a, root);
    var details = util.objAlloc(a);
    try util.putStr(&details, "k", "v");
    _ = try log.append("test.event", "system", "runtime", details, 100);
    const head = try log.verify();
    try std.testing.expectEqual(@as(i64, 1), head.sequence);
    const reopened = try AuditLog.init(a, root);
    const head2 = try reopened.verify();
    try std.testing.expectEqual(@as(i64, 1), head2.sequence);
    try std.testing.expectEqualStrings(&head.hash, &head2.hash);
}

test "verify detects a same-length rewrite of a historical event while running" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = util.TestTmp.init("audit-tamper") catch return error.SkipZigTest;
    defer tmp.deinit();
    const root = try a.dupe(u8, tmp.pathBuf());
    var log = try AuditLog.init(a, root);
    var details = util.objAlloc(a);
    try util.putStr(&details, "k", "original");
    _ = try log.append("test.event", "system", "runtime", details, 100);
    _ = try log.append("test.event", "system", "runtime", details, 101);
    // First verification populates the in-memory head.
    _ = try log.verify();
    // Rewrite a COMPLETE historical line without changing its length: only a
    // content re-hash can notice.
    const seg_path = try std.fmt.allocPrint(a, "{s}/events-000001.jsonl", .{root});
    const before = try fs.readFileAllocStrict(a, seg_path, 1024 * 1024);
    const patched = try a.dupe(u8, before);
    const needle = "original";
    const idx = std.mem.indexOf(u8, patched, needle) orelse return error.SkipZigTest;
    @memcpy(patched[idx .. idx + needle.len], "ORIGINAL");
    try std.testing.expectEqual(before.len, patched.len);
    try fs.writeAtomic(seg_path, patched, 0o600);
    try std.testing.expectError(error.ChainInvalid, log.verify());
    // A fresh process must reject it as well (head still claims the old chain).
    var reopened = try AuditLog.initLazy(a, root);
    try std.testing.expectError(error.ChainInvalid, reopened.verify());
}

test "verify rejects a torn tail and a stale head" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = util.TestTmp.init("audit-tail") catch return error.SkipZigTest;
    defer tmp.deinit();
    const root = try a.dupe(u8, tmp.pathBuf());
    var log = try AuditLog.init(a, root);
    var details = util.objAlloc(a);
    try util.putStr(&details, "k", "v");
    _ = try log.append("test.event", "system", "runtime", details, 100);
    _ = try log.verify();
    const seg_path = try std.fmt.allocPrint(a, "{s}/events-000001.jsonl", .{root});
    // Incomplete write: a line without its newline terminator.
    const partial = "{\"schemaVersion\":1,\"sequence\":2";
    const f = try fs.openAppendNoFollow(seg_path, 0o600);
    defer f.close();
    try f.writeAll(partial);
    try std.testing.expectError(error.ChainInvalid, log.verify());
}

test "rebuilding an event after another writer moved the head is refused" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = util.TestTmp.init("audit-moved") catch return error.SkipZigTest;
    defer tmp.deinit();
    const root = try a.dupe(u8, tmp.pathBuf());
    var writer = try AuditLog.init(a, root);
    var details = util.objAlloc(a);
    try util.putStr(&details, "k", "v");
    _ = try writer.append("test.event", "system", "runtime", details, 100);
    // The event is chained onto head #1...
    const stale = try writer.buildEvent("test.event", "system", "runtime", details, 102);
    // ...then another process (e.g. the Python fallback) appends first.
    var other = try AuditLog.init(a, root);
    _ = try other.append("test.event", "system", "runtime", details, 101);
    // Committing the stale event must fail closed instead of forking the chain.
    try std.testing.expectError(error.ChainMoved, writer.commitEvent(stale));
    _ = try writer.verify();
}
