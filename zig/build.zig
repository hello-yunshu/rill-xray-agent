const std = @import("std");

const BINARIES = [_][]const u8{
    "runtime",
    "agent",
    "apply",
    "auto-evaluate",
    "root-policy",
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

    const opts = b.addOptions();
    opts.addOption(bool, "audit_legacy_scan", audit_legacy_scan);

    inline for (BINARIES) |name| {
        const exe = b.addExecutable(.{
            .name = b.fmt("rill-xray-agent-{s}", .{name}),
            .root_module = b.createModule(.{
                .root_source_file = b.path(b.fmt("src/main_{s}.zig", .{name})),
                .target = target,
                .optimize = optimize,
            }),
            .linkage = .static,
        });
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
        .linkage = .static,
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
