const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const mod = b.addModule("vroom", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    const vroom_bench_mod = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = .ReleaseFast,
    });

    const bench_step = b.step("bench", "Build benchmarks in ReleaseFast mode");

    const benchmarks = [_]struct { name: []const u8, path: []const u8 }{
        .{ .name = "asymmetric", .path = "bench/asymmetric.zig" },
        .{ .name = "mpsc", .path = "bench/mpsc.zig" },
        .{ .name = "symmetric", .path = "bench/symmetric.zig" },
    };

    for (benchmarks) |bench| {
        const exe = b.addExecutable(.{
            .name = bench.name,
            .root_module = b.createModule(.{
                .root_source_file = b.path(bench.path),
                .target = target,
                .optimize = .ReleaseFast,
                .link_libc = true,
                .imports = &.{
                    .{ .name = "vroom", .module = vroom_bench_mod },
                },
            }),
        });
        exe.root_module.linkSystemLibrary("mimalloc", .{});

        const install = b.addInstallArtifact(exe, .{});
        bench_step.dependOn(&install.step);
        b.getInstallStep().dependOn(&install.step);
    }

    const mod_tests = b.addTest(.{
        .root_module = mod,
    });
    const run_mod_tests = b.addRunArtifact(mod_tests);

    const test_step = b.step("test", "Run tests");
    test_step.dependOn(&run_mod_tests.step);
}
