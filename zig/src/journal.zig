//! Read-only bounded event journal (the Runtime never writes host history).
//! Matches the Python fail-closed semantics: symlink rejection, historical
//! torn-tail corruption, eventId verification, sequence + segment continuity
//! and meta-ahead detection.
const std = @import("std");
const util = @import("util.zig");
const fs = @import("fsutil.zig");

pub const Allocator = std.mem.Allocator;
pub const JournalError = error{
    Corrupt,
    SymlinkSegment,
    MetaAhead,
    Io,
};

pub const EventJournal = struct {
    alloc: Allocator,
    root: []const u8,

    pub fn init(alloc: Allocator, root: []const u8) EventJournal {
        return .{ .alloc = alloc, .root = alloc.dupe(u8, root) catch root };
    }

    fn segmentNames(self: *EventJournal) !std.array_list.Managed([]const u8) {
        var out = std.array_list.Managed([]const u8).init(util.scratch());
        const names = fs.listNames(util.scratch(), self.root) catch return out;
        for (names) |name| {
            if (!util.startsWith(name, "events-") or !util.endsWith(name, ".jsonl")) continue;
            const rest = name["events-".len .. name.len - ".jsonl".len];
            var numeric = rest.len > 0;
            for (rest) |c| if (!std.ascii.isDigit(c)) {
                numeric = false;
            };
            if (numeric) try out.append(name);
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

    /// Read-only recovery: validates every complete line and returns events in
    /// append order. A torn tail is skipped only on the newest segment.
    pub fn read(self: *EventJournal, limit: ?usize) ![]util.Value {
        const names = try self.segmentNames();
        if (names.items.len == 0) return &[_]util.Value{};
        var events = std.array_list.Managed(util.Value).init(util.scratch());
        var max_sequence: i64 = 0;
        var newest: i64 = 0;
        for (names.items) |name| newest = @max(newest, segNum(name));
        var prev_numbers = std.array_list.Managed(i64).init(util.scratch());
        for (names.items) |name| {
            const p = self.path(name);
            if (fs.isSymlink(p)) return JournalError.SymlinkSegment;
            try prev_numbers.append(segNum(name));
        }
        for (prev_numbers.items, 0..) |num, idx| {
            if (idx > 0 and num != prev_numbers.items[idx - 1] + 1) return JournalError.Corrupt;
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
            var it = std.mem.splitScalar(u8, complete, '\n');
            while (it.next()) |line| {
                if (line.len == 0) continue;
                const parsed = util.parse(util.scratch(), line) catch return JournalError.Corrupt;
                const v = parsed.value;
                if (!util.isObj(v)) return JournalError.Corrupt;
                if ((util.getInt(v, "schemaVersion") orelse 0) != 1) return JournalError.Corrupt;
                const event_id = util.getStr(v, "eventId") orelse return JournalError.Corrupt;
                var base = util.objAlloc(util.scratch());
                var oit = v.object.iterator();
                while (oit.next()) |e| {
                    if (util.eql(e.key_ptr.*, "eventId")) continue;
                    try base.object.put(util.scratch(), e.key_ptr.*, e.value_ptr.*);
                }
                const hex = util.digestHex(util.scratch(), base) catch return JournalError.Corrupt;
                if (!util.eql(&hex, event_id)) return JournalError.Corrupt;
                const seq = util.getInt(v, "sequence") orelse return JournalError.Corrupt;
                if (seen.contains(seq)) return JournalError.Corrupt;
                try seen.put(seq, {});
                try events.append(v);
                max_sequence = @max(max_sequence, seq);
            }
        }
        // Sequence continuity of the surviving suffix.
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
        // Meta must never claim committed events no verified segment holds.
        const meta_path = std.fmt.allocPrint(util.scratch(), "{s}/meta.json", .{self.root}) catch return JournalError.Io;
        if (fs.exists(meta_path) and !fs.isSymlink(meta_path)) {
            if (fs.readJson(util.scratch(), meta_path)) |parsed| {
                defer parsed.deinit();
                const v = parsed.value;
                if ((util.getInt(v, "schemaVersion") orelse 0) == 1) {
                    if (util.getInt(v, "nextSequence")) |next_seq| {
                        if (next_seq - 1 > max_sequence) return JournalError.MetaAhead;
                    }
                }
            } else |_| {}
        }
        if (limit) |n| {
            if (events.items.len > n) {
                const start = events.items.len - n;
                const slice = try util.scratch().alloc(util.Value, n);
                @memcpy(slice, events.items[start..]);
                return slice;
            }
        }
        return events.toOwnedSlice();
    }

    pub fn verify(self: *EventJournal) !struct { events: usize, segments: usize, totalBytes: u64 } {
        const events = try self.read(null);
        const names = try self.segmentNames();
        return .{ .events = events.len, .segments = names.items.len, .totalBytes = self.totalBytes() };
    }
};

pub fn segNum(name: []const u8) i64 {
    const rest = name["events-".len .. name.len - ".jsonl".len];
    return std.fmt.parseInt(i64, rest, 10) catch 0;
}
