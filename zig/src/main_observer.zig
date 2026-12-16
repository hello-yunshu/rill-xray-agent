//! rill-xray-agent-observer: native root oneshot observation entrypoint.
//! Environment contract is identical to rill_xray_agent_observe.py.
const std = @import("std");
const lib = @import("lib.zig");
const util = lib.util;
const observer = lib.observer;

fn run(alloc: std.mem.Allocator) !void {
    _ = util.setScratch(alloc);

    const paths = observer.Paths{
        .root = observer.envOrDefault("RILL_XRAY_HOST_ROOT", "/etc/" ++ .{ 'i', 'd', 'l', 'e', 'l', 'e', 'o' }),
        .rill_config = observer.envOrDefault("RILL_XRAY_AGENT_RUNTIME_CONFIG", "/etc/rill-xray-agent/config.json"),
        .output = observer.envOrDefault("RILL_XRAY_AGENT_OUTPUT", "/var/lib/rill-xray-agent-xray/status/xray-observation.json"),
        .topology = observer.envOrDefault("RILL_XRAY_AGENT_TOPOLOGY", "/var/lib/rill-xray-agent-xray/status/route-topology.json"),
        .generation = observer.envOrDefault("RILL_XRAY_AGENT_GENERATION", "/var/lib/rill-xray-agent-root/generation"),
        .history = observer.envOrDefault("RILL_XRAY_AGENT_HISTORY", "/var/lib/rill-xray-agent-xray/history"),
        .lock = observer.envOrDefault("RILL_XRAY_AGENT_LOCK", "/var/lib/rill-xray-agent-xray/.observer.lock"),
    };

    // Live collection happens before the mutex, exactly as the Python
    // observer did. Only the recover/derive/journal/replace critical section
    // is serialized.
    const collected = try observer.collectObservation(alloc, paths);

    var lock = try observer.ObserverLock.acquire(paths.lock);
    defer lock.release();

    var journal = lib.journal.EventJournal.initWriter(
        alloc,
        paths.history,
        observer.SEGMENT_BYTES,
        observer.TOTAL_BYTES,
    );
    _ = try journal.recover();

    const checkpoint_path = try std.fmt.allocPrint(
        alloc,
        "{s}/{s}",
        .{ lib.fsutil.dirname(paths.output), observer.CHECKPOINT_NAME },
    );
    const recovered = try observer.recoverPendingTransition(
        alloc,
        &journal,
        paths.output,
        checkpoint_path,
        null,
    );
    const previous = if (recovered) |value| value else readPreviousObservation(alloc, paths.output);
    _ = try observer.commitTransition(
        alloc,
        &journal,
        paths.output,
        checkpoint_path,
        previous,
        collected.data,
        null,
    );

    // Topology is read and published after the observation transition, under
    // the same observer lock. A missing/invalid config yields an empty rules
    // projection; it never blocks the observation or leaks raw config.
    var whole_sha: []const u8 = "";
    const routing = try observer.readXrayRouting(alloc, collected.xray_config, &whole_sha);
    const intent = observer.readManagedIntent(alloc, paths.rill_config);
    const topology = try observer.projectTopology(
        alloc,
        routing orelse .null,
        observer.readGeneration(paths.generation),
        whole_sha,
        util.nowSeconds(),
        intent,
    );
    try lib.fsutil.writeJson(alloc, paths.topology, topology, 0o640);

    // Python prints json.dumps(data, sort_keys=True): default spaces and
    // ensure_ascii. All persisted observer strings are ASCII; pyJsonDumps
    // supplies the same spacing and key ordering.
    const stdout_json = try util.pyJsonDumps(alloc, collected.data);
    _ = std.os.linux.write(1, stdout_json.ptr, stdout_json.len);
    _ = std.os.linux.write(1, "\n", 1);
}

fn readPreviousObservation(alloc: std.mem.Allocator, path: []const u8) ?util.Value {
    const st = lib.fsutil.statTry(path) catch return null;
    if (st == null) return null;
    if (std.os.linux.S.ISLNK(st.?.mode) or !std.os.linux.S.ISREG(st.?.mode)) return null;
    const parsed = lib.fsutil.readJson(alloc, path) catch return null;
    if (!util.isObj(parsed.value)) return null;
    return parsed.value;
}

pub fn main(init: std.process.Init) void {
    util.setEnviron(init.minimal.environ);
    run(init.arena.allocator()) catch |err| {
        std.debug.print("rill-xray-agent-observer: {s}\n", .{@errorName(err)});
        std.process.exit(1);
    };
}
