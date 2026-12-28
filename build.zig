const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const filters = b.option([]const []const u8, "test-filter", "Only run tests whose name contains this") orelse &.{};

    const scaupdb = b.addModule("scaupdb", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    const exe = b.addExecutable(.{ .name = "scaupdb", .root_module = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "scaupdb", .module = scaupdb }},
    }) });
    b.installArtifact(exe);

    const run = b.addRunArtifact(exe);
    run.step.dependOn(b.getInstallStep());
    if (b.args) |args| run.addArgs(args);
    b.step("run", "Run the command line program").dependOn(&run.step);

    const runner: std.Build.Step.Compile.TestRunner = .{ .path = b.path("test/runner.zig"), .mode = .simple };
    const tests = b.addTest(.{ .root_module = scaupdb, .filters = filters, .test_runner = runner });
    const test_step = b.step("test", "Run the test suite");
    // Parts that run at the same time.
    const parts = 12;
    for (0..parts) |part| {
        const run_part = b.addRunArtifact(tests);
        run_part.addArgs(&.{ b.fmt("{d}", .{part}), b.fmt("{d}", .{parts}) });
        run_part.expectExitCode(0);
        test_step.dependOn(&run_part.step);
    }
    b.step("test-build", "Build the test suite without running it").dependOn(&b.addInstallArtifact(tests, .{}).step);
    // The command line has tests of its own.
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = exe.root_module, .filters = filters })).step);

    const wasm_target = b.resolveTargetQuery(.{ .cpu_arch = .wasm32, .os_tag = .freestanding });
    const probe = b.addExecutable(.{
        .name = "probe",
        .root_module = b.createModule(.{
            .root_source_file = b.path("wasm/probe.zig"),
            .target = wasm_target,
            .optimize = .ReleaseSmall,
        }),
    });
    probe.entry = .disabled;
    probe.rdynamic = true;
    const install_probe = b.addInstallArtifact(probe, .{ .dest_dir = .{ .override = .{ .custom = "wasm" } } });
    b.step("wasm-probe", "Build the browser probe that returns 42").dependOn(&install_probe.step);

    const wasi_target = b.resolveTargetQuery(.{ .cpu_arch = .wasm32, .os_tag = .wasi });
    const query = b.addExecutable(.{
        .name = "scaupdb",
        .root_module = b.createModule(.{
            .root_source_file = b.path("wasm/query.zig"),
            .target = wasi_target,
            .optimize = .ReleaseSmall,
            .imports = &.{.{ .name = "scaupdb", .module = b.createModule(.{
                .root_source_file = b.path("src/root.zig"),
                .target = wasi_target,
                .optimize = .ReleaseSmall,
            }) }},
        }),
    });
    query.entry = .disabled;
    query.rdynamic = true;
    const install_query = b.addInstallArtifact(query, .{ .dest_dir = .{ .override = .{ .custom = "wasm" } } });
    b.step("wasm-query", "Build the single-thread browser query module").dependOn(&install_query.step);
}
