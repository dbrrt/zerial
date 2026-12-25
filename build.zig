const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const with_pkl = b.option(bool, "pkl", "Provide the zerial-pkl module and run its tests") orelse false;
    // Which step runs is unknown while this function executes, so fetching needs an option.
    const with_corpora = b.option(bool, "corpora", "Fetch the public suites for the conformance step") orelse false;
    const filters = b.option([]const []const u8, "test-filter", "Only run tests whose name contains this") orelse &.{};

    const zerial = b.addModule("zerial", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    const test_step = b.step("test", "Run the test suite");
    const unit = b.addTest(.{ .root_module = zerial, .filters = filters });
    test_step.dependOn(&b.addRunArtifact(unit).step);
    const suite = b.addTest(.{ .filters = filters, .root_module = b.createModule(.{
        .root_source_file = b.path("tests/all.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "zerial", .module = zerial }},
    }) });
    test_step.dependOn(&b.addRunArtifact(suite).step);

    // Lazy dependencies are fetched only when the option or step that needs them is used.
    if (with_pkl) if (b.lazyDependency("pkl", .{ .target = target, .optimize = optimize })) |dep| {
        const module = b.addModule("zerial-pkl", .{
            .root_source_file = b.path("src/pkl.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "zerial", .module = zerial },
                .{ .name = "pkl", .module = dep.module("pkl") },
            },
        });
        const pkl_tests = b.addTest(.{ .filters = filters, .root_module = b.createModule(.{
            .root_source_file = b.path("tests/pkl.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "zerial", .module = zerial },
                .{ .name = "zerial-pkl", .module = module },
            },
        }) });
        const run = b.addRunArtifact(pkl_tests);
        run.has_side_effects = true; // depends on the installed pkl
        b.step("test-pkl", "Run the Pkl tests (needs pkl on PATH)").dependOn(&run.step);
        test_step.dependOn(&run.step);
    };

    const fuzz = b.step("fuzz", "Fuzz every decoder in parallel: zig build fuzz -- <seconds>");
    const fuzzer = b.addExecutable(.{ .name = "fuzz", .root_module = b.createModule(.{
        .root_source_file = b.path("tests/fuzz.zig"),
        .target = target,
        .optimize = .ReleaseSafe,
        .imports = &.{.{ .name = "zerial", .module = zerial }},
    }) });
    for ([_][]const u8{ "json", "messagepack", "cbor", "zon", "yaml", "csv" }) |format| {
        const run = b.addRunArtifact(fuzzer);
        run.has_side_effects = true;
        run.expectExitCode(0); // captures output, which lets the processes run side by side
        run.addArg(format);
        if (b.args) |args| run.addArgs(args) else run.addArg("30");
        fuzz.dependOn(&run.step);
    }

    const conformance = b.step("conformance", "Run the public conformance suites (needs -Dcorpora)");
    if (!with_corpora) conformance.dependOn(&b.addFail("run `zig build conformance -Dcorpora`").step);
    const runner = b.addExecutable(.{ .name = "conformance", .root_module = b.createModule(.{
        .root_source_file = b.path("tests/conformance.zig"),
        .target = target,
        .optimize = .ReleaseSafe,
        .imports = &.{.{ .name = "zerial", .module = zerial }},
    }) });
    for ([_][2][]const u8{
        .{ "json", "json_test_suite" },
        .{ "yaml", "yaml_test_suite" },
        .{ "cbor", "cbor_test_vectors" },
        .{ "msgpack", "msgpack_test_suite" },
    }) |entry| if (with_corpora) if (b.lazyDependency(entry[1], .{})) |dep| {
        const run = b.addRunArtifact(runner);
        run.addArg(entry[0]);
        run.addDirectoryArg(dep.path("."));
        conformance.dependOn(&run.step);
    };

    const fast = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = .ReleaseFast,
    });
    const bench = b.addExecutable(.{ .name = "bench-json", .root_module = b.createModule(.{
        .root_source_file = b.path("bench/json.zig"),
        .target = target,
        .optimize = .ReleaseFast,
        .imports = &.{.{ .name = "zerial", .module = fast }},
    }) });
    const bench_run = b.addRunArtifact(bench);
    bench_run.has_side_effects = true;
    b.step("bench", "Compare JSON throughput with std.json").dependOn(&bench_run.step);

    const compare = b.addExecutable(.{ .name = "compare", .root_module = b.createModule(.{
        .root_source_file = b.path("bench/compare/zerial.zig"),
        .target = target,
        .optimize = .ReleaseFast,
        .imports = &.{.{ .name = "zerial", .module = fast }},
    }) });
    b.step("compare", "Build the zerial part of bench/compare/run.sh").dependOn(&b.addInstallArtifact(compare, .{}).step);
}
