//! Bounded event journal with the Python-compatible read and writer recovery
//! contract: symlink rejection, historical torn-tail corruption, eventId
//! verification, sequence + segment continuity, meta-ahead detection and
//! oldest-segment rollover after the new event is durable.
const std = @import("std");
const util = @import("util.zig");
const fs = @import("fsutil.zig");

pub const Allocator = std.mem.Allocator;
const linux = std.os.linux;

pub const JournalError = error{
    Corrupt,
    SymlinkSegment,
    MetaAhead,
    EventTooLarge,
    Io,
    OutOfMemory,
};

pub const EventJournal = struct {
    alloc: Allocator,
    root: []const u8,
    segment_bytes: usize = 512 * 1024,
    total_bytes: usize = 4 * 1024 * 1024,

    pub fn init(alloc: Allocator, root: []const u8) EventJournal {
        return .{ .alloc = alloc, .root = alloc.dupe(u8, root) catch root };
    }

    /// Writer configuration used by the root observer. The Runtime keeps the
    /// default read-only view constructed by `init`.
    pub fn initWriter(alloc: Allocator, root: []const u8, segment_bytes: usize, total_bytes: usize) EventJournal {
        var j = init(alloc, root);
        j.segment_bytes = segment_bytes;
        j.total_bytes = total_bytes;
        return j;
    }

    pub const Recovery = struct {
        nextSequence: i64,
        nextSegment: i64,
        events: []util.Value,
        metaReconciled: bool,
        truncatedTail: bool,
    };

    const Meta = struct { nextSequence: i64, nextSegment: i64 };

    fn segmentNames(self: *EventJournal) !std.array_list.Managed([]const u8) {
        var out = std.array_list.Managed([]const u8).init(util.scratch());
        const names = fs.listNamesStrict(util.scratch(), self.root) catch |err| switch (err) {
            fs.FsError.FileNotFound => return out,
            else => return err,
        };
        for (names) |name| {
            if (!util.startsWith(name, "events-") or !util.endsWith(name, ".jsonl")) continue;
            const rest = name["events-".len .. name.len - ".jsonl".len];
            var numeric = rest.len > 0;
            for (rest) |c| if (!std.ascii.isDigit(c)) {
                numeric = false;
            };
            if (!numeric) return JournalError.Corrupt;
            try out.append(name);
        }
        std.mem.sort([]const u8, out.items, {}, struct {
            fn lt(_: void, a: []const u8, b: []const u8) bool {
                return segNum(a) < segNum(b);
            }
        }.lt);
        return out;
    }

    pub fn totalBytes(self: *EventJournal) u64 {
        var total: u64 = 0;
        const names = self.segmentNames() catch return 0;
        for (names.items) |name| {
            if (fs.isSymlink(self.path(name))) continue;
            total += fs.fileSize(self.path(name)) catch 0;
        }
        return total;
    }

    fn path(self: *EventJournal, name: []const u8) []const u8 {
        return std.fmt.allocPrint(util.scratch(), "{s}/{s}", .{ self.root, name }) catch name;
    }

    fn metaPath(self: *EventJournal) []const u8 {
        return std.fmt.allocPrint(util.scratch(), "{s}/meta.json", .{self.root}) catch "meta.json";
    }

    fn readMeta(self: *EventJournal) JournalError!?Meta {
        const p = self.metaPath();
        // lstat first: a symlink is rejected even when its target is absent.
        if (fs.statTry(p) catch return JournalError.Io) |st| {
            if (linux.S.ISLNK(st.mode)) return JournalError.SymlinkSegment;
            if (!linux.S.ISREG(st.mode)) return null;
        } else return null;
        const parsed = fs.readJson(util.scratch(), p) catch return null;
        defer parsed.deinit();
        const v = parsed.value;
        if (!util.isObj(v) or (util.getInt(v, "schemaVersion") orelse 0) != 1) return null;
        const ns = util.parseI64(util.get(v, "nextSequence") orelse return null) orelse return null;
        const nseg = util.parseI64(util.get(v, "nextSegment") orelse return null) orelse return null;
        return .{ .nextSequence = ns, .nextSegment = nseg };
    }

    fn writeMeta(self: *EventJournal, next_sequence: i64, next_segment: i64) !void {
        var v = util.objAlloc(util.scratch());
        try util.putInt(&v, "schemaVersion", 1);
        try util.putInt(&v, "nextSequence", next_sequence);
        try util.putInt(&v, "nextSegment", next_segment);
        fs.writeJson(util.scratch(), self.metaPath(), v, 0o640) catch return JournalError.Io;
    }

    fn truncateNewestTail(target_path: []const u8, complete_len: usize) !void {
        const f = fs.createNoFollow(target_path, 0o640, false) catch return JournalError.Io;
        errdefer f.close();
        const st = fs.fdStat(f) catch {
            f.close();
            return JournalError.Io;
        };
        if (!linux.S.ISREG(st.mode)) {
            f.close();
            return JournalError.Corrupt;
        }
        const rc = linux.ftruncate(f.fd, @intCast(complete_len));
        if (linux.errno(rc) != .SUCCESS) {
            f.close();
            return JournalError.Io;
        }
        f.sync() catch {
            f.close();
            return JournalError.Io;
        };
        f.close();
    }

    /// Verified segment scan. Writer recovery repairs only a newline-incomplete
    /// tail on the newest segment; readers skip that uncommitted tail.
    fn scan(self: *EventJournal, repair_newest_tail: bool) JournalError!Recovery {
        const raw_meta = try self.readMeta();
        var events = std.array_list.Managed(util.Value).init(util.scratch());
        var max_sequence: i64 = 0;
        var newest: i64 = 0;
        var truncated = false;

        const names = self.segmentNames() catch |err| switch (err) {
            JournalError.Corrupt => return JournalError.Corrupt,
            // A fresh Runtime has no history directory yet; this is the
            // read-only equivalent of Python's empty journal.
            JournalError.Io => {
                if (!repair_newest_tail) {
                    const st = fs.statTry(self.root) catch return JournalError.Io;
                    if (st == null)
                        return Recovery{
                            .nextSequence = 1,
                            .nextSegment = 1,
                            .events = &[_]util.Value{},
                            .metaReconciled = false,
                            .truncatedTail = false,
                        };
                }
                return JournalError.Io;
            },
            else => return JournalError.Io,
        };
        for (names.items) |name| {
            const p = self.path(name);
            if (fs.isSymlink(p)) return JournalError.SymlinkSegment;
            newest = @max(newest, segNum(name));
        }
        for (names.items, 0..) |name, idx| {
            if (idx > 0 and segNum(name) != segNum(names.items[idx - 1]) + 1)
                return JournalError.Corrupt;
        }

        var seen = std.AutoHashMap(i64, void).init(util.scratch());
        defer seen.deinit();
        for (names.items) |name| {
            const num = segNum(name);
            const p = self.path(name);
            const raw = fs.readFileAlloc(util.scratch(), p, 256 * 1024 * 1024) catch return JournalError.Io;
            if (raw.len == 0) continue;
            var complete = raw;
            var tail: ?[]const u8 = null;
            if (!util.endsWith(raw, "\n")) {
                if (std.mem.lastIndexOfScalar(u8, raw, '\n')) |i| {
                    complete = raw[0 .. i + 1];
                    tail = raw[i + 1 ..];
                } else {
                    complete = raw[0..0];
                    tail = raw;
                }
            }
            if (tail != null and num != newest) return JournalError.Corrupt;
            if (tail != null and repair_newest_tail) {
                try truncateNewestTail(p, complete.len);
                fs.fsyncDir(self.root) catch return JournalError.Io;
                truncated = true;
            }
            var it = std.mem.splitScalar(u8, complete, '\n');
            while (it.next()) |line| {
                if (line.len == 0) continue;
                const parsed = util.parse(util.scratch(), line) catch return JournalError.Corrupt;
                const v = parsed.value;
                if (!util.isObj(v)) return JournalError.Corrupt;
                const event_id = util.getStr(v, "eventId") orelse return JournalError.Corrupt;
                var base = util.objAlloc(util.scratch());
                var oit = v.object.iterator();
                while (oit.next()) |e| {
                    if (util.eql(e.key_ptr.*, "eventId")) continue;
                    try base.object.put(util.scratch(), e.key_ptr.*, e.value_ptr.*);
                }
                const hex = util.digestHex(util.scratch(), base) catch return JournalError.Corrupt;
                if (!util.eql(&hex, event_id)) return JournalError.Corrupt;
                const sequence = util.parseI64(util.get(v, "sequence") orelse return JournalError.Corrupt) orelse return JournalError.Corrupt;
                if (sequence < 1 or sequence == std.math.maxInt(i64) or seen.contains(sequence)) return JournalError.Corrupt;
                try seen.put(sequence, {});
                try events.append(v);
                max_sequence = @max(max_sequence, sequence);
            }
        }

        if (events.items.len > 1) {
            std.mem.sort(util.Value, events.items, {}, struct {
                fn lt(_: void, a: util.Value, b: util.Value) bool {
                    return (util.getInt(a, "sequence") orelse 0) < (util.getInt(b, "sequence") orelse 0);
                }
            }.lt);
            var i: usize = 1;
            while (i < events.items.len) : (i += 1) {
                const a = util.getInt(events.items[i - 1], "sequence") orelse 0;
                const b = util.getInt(events.items[i], "sequence") orelse 0;
                if (b != a + 1) return JournalError.Corrupt;
            }
        }

        const next_sequence = max_sequence + 1;
        const next_segment = newest + 1;
        var reconciled = false;
        if (raw_meta) |meta| {
            if (meta.nextSequence > max_sequence + 1) return JournalError.MetaAhead;
            if (meta.nextSequence != next_sequence or meta.nextSegment != next_segment) {
                reconciled = true;
                // Runtime read-only verification never repairs bookkeeping.
                if (repair_newest_tail) try self.writeMeta(next_sequence, next_segment);
            }
        } else if (events.items.len > 0) {
            reconciled = true;
            if (repair_newest_tail) try self.writeMeta(next_sequence, next_segment);
        }

        return .{
            .nextSequence = next_sequence,
            .nextSegment = next_segment,
            .events = try events.toOwnedSlice(),
            .metaReconciled = reconciled,
            .truncatedTail = truncated,
        };
    }

    /// Read-only recovery: validates every complete line and returns events in
    /// append order. A torn tail is skipped only on the newest segment.
    pub fn read(self: *EventJournal, limit: ?usize) ![]util.Value {
        const state = try self.scan(false);
        const events = state.events;
        if (limit) |n| {
            if (events.len > n) {
                const start = events.len - n;
                const slice = try util.scratch().alloc(util.Value, n);
                @memcpy(slice, events[start..]);
                return slice;
            }
        }
        return events;
    }

    pub fn verify(self: *EventJournal) !struct { events: usize, segments: usize, totalBytes: u64 } {
        const events = try self.read(null);
        const names = try self.segmentNames();
        return .{ .events = events.len, .segments = names.items.len, .totalBytes = self.totalBytes() };
    }

    /// Writer recovery. The journal lock is held for the complete scan, torn
    /// tail truncation and meta reconciliation.
    pub fn recover(self: *EventJournal) !Recovery {
        try fs.mkdirp(self.root);
        const lock_path = try std.fmt.allocPrint(util.scratch(), "{s}/.journal.lock", .{self.root});
        var lock = try fs.FileLock.acquire(lock_path);
        defer lock.release();
        return self.scan(true);
    }

    /// Append one complete canonical event, fsync it, roll over old segments
    /// and only then update advisory meta. Returns the committed event.
    pub fn appendEvent(self: *EventJournal, event: util.Value) !util.Value {
        if (!util.isObj(event)) return JournalError.Corrupt;
        if ((util.getInt(event, "schemaVersion") orelse 0) != 1) return JournalError.Corrupt;
        const event_type = util.getStr(event, "eventType") orelse return JournalError.Corrupt;
        if (event_type.len == 0) return JournalError.Corrupt;

        try fs.mkdirp(self.root);
        const lock_path = try std.fmt.allocPrint(util.scratch(), "{s}/.journal.lock", .{self.root});
        var lock = try fs.FileLock.acquire(lock_path);
        defer lock.release();
        const state = try self.scan(true);

        var out = util.objAlloc(util.scratch());
        var it = event.object.iterator();
        while (it.next()) |e| try out.object.put(util.scratch(), e.key_ptr.*, e.value_ptr.*);
        try util.putInt(&out, "sequence", state.nextSequence);
        if (out.object.getPtr("capturedAtEpochSeconds") == null)
            try util.putInt(&out, "capturedAtEpochSeconds", util.nowSeconds());
        if (util.getStr(out, "eventId") == null or util.getStr(out, "eventId").?.len == 0) {
            var base = util.objAlloc(util.scratch());
            var bit = out.object.iterator();
            while (bit.next()) |e| {
                if (util.eql(e.key_ptr.*, "eventId")) continue;
                try base.object.put(util.scratch(), e.key_ptr.*, e.value_ptr.*);
            }
            const hex = try util.digestHex(util.scratch(), base);
            try util.putStr(&out, "eventId", try util.scratch().dupe(u8, &hex));
        }

        const body = try util.canonicalAlloc(util.scratch(), out);
        const line = try std.fmt.allocPrint(util.scratch(), "{s}\n", .{body});
        if (line.len > self.segment_bytes) return JournalError.EventTooLarge;

        var seg_num = state.nextSegment - 1;
        if (seg_num < 1) seg_num = 1;
        var name = try std.fmt.allocPrint(util.scratch(), "events-{d:0>6}.jsonl", .{@as(u64, @intCast(seg_num))});
        var p = self.path(name);
        if (fs.fileSize(p)) |size| {
            if (size + line.len > self.segment_bytes) {
                seg_num += 1;
                name = try std.fmt.allocPrint(util.scratch(), "events-{d:0>6}.jsonl", .{@as(u64, @intCast(seg_num))});
                p = self.path(name);
            }
        } else |err| switch (err) {
            fs.FsError.FileNotFound => {},
            else => return JournalError.Io,
        }

        const f = fs.openAppendNoFollow(p, 0o640) catch return JournalError.Io;
        var ok = false;
        defer if (!ok) f.close();
        f.writeAll(line) catch return JournalError.Io;
        f.sync() catch return JournalError.Io;
        f.close();
        ok = true;
        fs.fsyncDir(self.root) catch return JournalError.Io;

        while (self.totalBytes() > self.total_bytes) {
            const names = try self.segmentNames();
            if (names.items.len <= 1) break;
            const victim = names.items[0];
            fs.unlinkStrict(self.path(victim)) catch return JournalError.Io;
            fs.fsyncDir(self.root) catch return JournalError.Io;
        }
        try self.writeMeta(state.nextSequence + 1, seg_num + 1);
        return out;
    }

    pub fn hasTransition(self: *EventJournal, transition_id: []const u8) !bool {
        if (transition_id.len == 0) return false;
        const events = try self.read(null);
        for (events) |event| {
            if (util.getStr(event, "transitionId")) |tid| {
                if (util.eql(tid, transition_id)) return true;
            }
        }
        return false;
    }
};

pub fn segNum(name: []const u8) i64 {
    const rest = name["events-".len .. name.len - ".jsonl".len];
    return std.fmt.parseInt(i64, rest, 10) catch 0;
}

test "writer append recovery and bounded rollover" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const previous_scratch = util.setScratch(a);
    defer _ = util.setScratch(previous_scratch);
    var tmp = try util.TestTmp.init("journal-writer");
    defer tmp.deinit();
    const root = try std.fmt.allocPrint(a, "{s}/history", .{tmp.pathBuf()});
    var j = EventJournal.initWriter(a, root, 600, 1800);

    for (0..60) |i| {
        var e = util.objAlloc(a);
        try util.putInt(&e, "schemaVersion", 1);
        try util.putStr(&e, "eventType", "xray_config_changed");
        try util.putStr(&e, "component", "xray");
        var facts = util.objAlloc(a);
        try util.putInt(&facts, "i", @intCast(i));
        try util.put(&e, "facts", facts);
        _ = try j.appendEvent(e);
    }
    const events = try j.read(null);
    try std.testing.expect(events.len > 1);
    var first_seq = util.getInt(events[0], "sequence").?;
    for (events, 0..) |event, i| {
        const seq = util.getInt(event, "sequence").?;
        if (i != 0) try std.testing.expectEqual(first_seq + 1, seq);
        first_seq = seq;
    }
    try std.testing.expect(j.totalBytes() <= 1800);
    const names = try j.segmentNames();
    try std.testing.expect(names.items.len > 1);
    for (names.items) |name| try std.testing.expectEqualStrings("events-", name[0..7]);

    // Reconstruct nextSequence from durable segments after deleting meta.
    try fs.unlinkStrict(j.metaPath());
    const recovery = try j.recover();
    try std.testing.expect(recovery.metaReconciled);
    const last_seq = util.getInt(events[events.len - 1], "sequence").?;
    try std.testing.expectEqual(last_seq + 1, recovery.nextSequence);
    var next = util.objAlloc(a);
    try util.putInt(&next, "schemaVersion", 1);
    try util.putStr(&next, "eventType", "baseline_observed");
    try util.putStr(&next, "component", "agent");
    try util.put(&next, "facts", util.objAlloc(a));
    _ = try j.appendEvent(next);
    const after = try j.read(null);
    try std.testing.expectEqual(last_seq + 1, util.getInt(after[after.len - 1], "sequence").?);
}

test "newest torn tail truncates and historical torn tail fails closed" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const previous_scratch = util.setScratch(a);
    defer _ = util.setScratch(previous_scratch);
    var tmp = try util.TestTmp.init("journal-torn");
    defer tmp.deinit();
    const root = try std.fmt.allocPrint(a, "{s}/history", .{tmp.pathBuf()});
    var j = EventJournal.initWriter(a, root, 400, 100000);
    for (0..10) |_| {
        var e = util.objAlloc(a);
        try util.putInt(&e, "schemaVersion", 1);
        try util.putStr(&e, "eventType", "xray_config_changed");
        try util.putStr(&e, "component", "xray");
        try util.put(&e, "facts", util.objAlloc(a));
        _ = try j.appendEvent(e);
    }
    const names = try j.segmentNames();
    try std.testing.expect(names.items.len > 1);

    // Torn tail on the oldest closed segment is never repaired.
    const oldest = j.path(names.items[0]);
    const f = try fs.openAppendNoFollow(oldest, 0o640);
    try f.writeAll("{\"partial\":true");
    f.close();
    try std.testing.expectError(JournalError.Corrupt, j.recover());
    const raw = try fs.readFileAlloc(a, oldest, 1024 * 1024);
    try std.testing.expect(util.endsWith(raw, "{\"partial\":true"));
}
