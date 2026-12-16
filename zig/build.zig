const std = @import("std");

const BINARIES = [_]struct { file: []const u8, name: []const u8 }{
    .{ .file = "main_cli.zig", .name = "rill-xray-agent" },
    .{ .file = "main_runtime.zig", .name = "rill-xray-agent-runtime" },
    .{ .file = "main_agent.zig", .name = "rill-xray-agent-agent" },
    .{ .file = "main_apply.zig", .name = "rill-xray-agent-apply" },
    .{ .file = "main_auto-evaluate.zig", .name = "rill-xray-agent-auto-evaluate" },
    .{ .file = "main_root-policy.zig", .name = "rill-xray-agent-root-policy" },
    .{ .file = "main_observer.zig", .name = "rill-xray-agent-observe" },
    .{ .file = "main_verify.zig", .name = "rill-xray-agent-verify" },
    .{ .file = "main_inspect.zig", .name = "rill-xray-agent-inspect" },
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

    inline for (BINARIES) |spec| {
        const exe = b.addExecutable(.{
            .name = spec.name,
            .root_module = b.createModule(.{
                .root_source_file = b.path(b.fmt("src/{s}", .{spec.file})),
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
