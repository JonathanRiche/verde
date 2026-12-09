const std = @import("std");

/// Dependency-light operator CLI for the standalone Verde runtime.
pub fn build(b: *std.Build) void {
    // Server artifacts deploy to other machines, so they must never inherit
    // the build host's CPU features (an AVX-512 host would emit instructions
    // that SIGILL on a lesser deployment CPU). Default to the architecture
    // baseline; opt back into host tuning with an explicit `-Dcpu=native`.
    const target = b.standardTargetOptions(.{ .default_target = .{ .cpu_model = .baseline } });
    const optimize = b.standardOptimizeOption(.{});
    const version = b.option([]const u8, "version", "Version embedded in verde-server") orelse
        envVar(b, "VERDE_VERSION") orelse
        "0.0.0";
    const version_z: [:0]const u8 = b.allocator.dupeSentinel(u8, version, 0) catch @panic("OOM");
    const build_options = b.addOptions();
    build_options.addOption([:0]const u8, "version", version_z);

    // Only the std-only QR encoder is shared from headless; the server stays
    // dependency-light and does not import the full headless package.
    const qr_module = b.createModule(.{
        .root_source_file = b.path("../headless/src/qr.zig"),
        .target = target,
        .optimize = optimize,
    });
    const imports = [_]std.Build.Module.Import{
        .{ .name = "build_options", .module = build_options.createModule() },
        .{ .name = "verde_qr", .module = qr_module },
    };
    const exe = b.addExecutable(.{
        .name = "verde-server",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &imports,
        }),
    });
    exe.root_module.link_libc = true;
    b.installArtifact(exe);

    const server_step = b.step("server", "Build and install verde-server");
    server_step.dependOn(b.getInstallStep());

    const tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &imports,
        }),
    });
    tests.root_module.link_libc = true;
    _ = tests.getEmittedBin();
    const test_step = b.step("test", "Run verde-server unit tests");
    const host = b.graph.host.result;
    const is_native = target.result.os.tag == host.os.tag and
        target.result.cpu.arch == host.cpu.arch and
        target.result.abi == host.abi;
    if (is_native) {
        test_step.dependOn(&b.addRunArtifact(tests).step);
    } else {
        test_step.dependOn(&tests.step);
    }
}

/// Zig 0.17 caches the build configuration without hashing the environment,
/// so a cached configuration would keep stale values. Reading the environment
/// therefore opts this build out of that cache, matching Zig 0.16 where
/// `build()` always ran.
fn envVar(b: *std.Build, name: []const u8) ?[]const u8 {
    b.graph.poisonCache();
    return b.graph.environ_map.get(name);
}
