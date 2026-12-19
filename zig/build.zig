const std = @import("std");

pub const PRODUCTION_BINARIES = [_][]const u8{
    "runtime",  "agent",  "cli",    "apply",   "auto-evaluate", "root-policy",
    "observer", "manage", "rillml", "install",
};

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{ .preferred_optimize_mode = .ReleaseSafe });
    // Benchmark-only baseline: reproduce the legacy O(N) audit append scan.
    const audit_legacy_scan = b.option(
        bool,
        "audit-legacy-scan",
        "use the legacy full-chain scan on every append (benchmark baseline)",
    ) orelse false;
    const root_txn_fault_injection = b.option(
        bool,
        "root-txn-fault-injection",
        "compile explicit root-transaction fault points for isolated tests",
    ) orelse false;
    const rillml_test_hooks = b.option(
        bool,
        "rillml-test-hooks",
        "build the isolated RillML black-box test entrypoint with fixture hooks",
    ) orelse false;

    const apply_test_hooks = b.option(
        bool,
        "apply-test-hooks",
        "compile isolated apply process-test hooks",
    ) orelse false;

    const opts = b.addOptions();
    opts.addOption(bool, "audit_legacy_scan", audit_legacy_scan);
    opts.addOption(bool, "root_txn_fault_injection", root_txn_fault_injection);
    opts.addOption(bool, "rillml_test_hooks", rillml_test_hooks);
    opts.addOption(bool, "apply_test_hooks", apply_test_hooks);

    inline for (PRODUCTION_BINARIES) |name| {
        const artifact_name = if (comptime std.mem.eql(u8, name, "cli"))
            "rill-xray-agent"
        else
            b.fmt("rill-xray-agent-{s}", .{name});
        const exe = b.addExecutable(.{
            .name = artifact_name,
            .root_module = b.createModule(.{
                .root_source_file = b.path(b.fmt("src/main_{s}.zig", .{name})),
                .target = target,
                .optimize = optimize,
            }),
            .linkage = .static,
        });
        // ReleaseSafe keeps runtime safety checks; stripping only removes
        // DWARF/symbol tables. The static payload shrinks ~88% (x86_64 total
        // ~53.8 MB -> ~6.6 MB), which also reduces install/upgrade I/O and
        // tar/zip release asset size without changing behaviour.
        exe.root_module.strip = true;
        exe.root_module.addOptions("build_options", opts);
        b.installArtifact(exe);
    }

    // Benchmark-only driver (same build_options as the daemons, so the legacy
    // baseline binary and the optimized binary share one source of truth).
    const bench = b.addExecutable(.{
        .name = "rill-xray-agent-auditbench",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/tool_audit_bench.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    bench.root_module.addOptions("build_options", opts);
    b.installArtifact(bench);

    const tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/tests.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    tests.root_module.addOptions("build_options", opts);
    const run_tests = b.addRunArtifact(tests);
    const test_step = b.step("test", "Run native unit tests");
    test_step.dependOn(&run_tests.step);
}
