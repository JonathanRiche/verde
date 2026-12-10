const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const module = b.addModule("zig_treesitter", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .sanitize_c = .off,
    });
    configureModule(b, module, target, optimize);

    const test_step = b.step("test", "Run unit tests");
    const tests = b.addTest(.{
        .root_module = createRootModule(b, target, optimize),
    });
    test_step.dependOn(&b.addRunArtifact(tests).step);

    const fmt_check = b.addFmt(.{ .paths = b.pathList(&.{ "src", "build.zig", "build.zig.zon", "vendor" }), .check = true });
    test_step.dependOn(&fmt_check.step);
}

fn createRootModule(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
) *std.Build.Module {
    const module = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .sanitize_c = .off,
    });
    configureModule(b, module, target, optimize);
    return module;
}

fn configureModule(
    b: *std.Build,
    module: *std.Build.Module,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
) void {
    const c_flags = &.{"-DNDEBUG"};

    // Zig 0.17 removed @cImport; the C API is translated by the build graph.
    const api = b.addTranslateC(.{
        .root_source_file = b.path("vendor/tree-sitter/lib/include/tree_sitter/api.h"),
        .target = target,
        .optimize = optimize,
    });
    if (target.result.abi.isAndroid()) {
        // The header translator does not inherit the consumer's Android libc
        // file, so without the NDK sysroot Clang falls back to host /usr/include
        // (which fails on Ubuntu multiarch when cross-translating aarch64).
        // Bionic's fortify/nullability overloads also cannot be represented by
        // translate-c; these macros only affect header translation, not lib.c.
        const api_level = b.fmt("{d}", .{target.result.os.version_range.linux.android});
        api.defineCMacro("_FORTIFY_SOURCE", "0");
        api.defineCMacro("__ANDROID_MIN_SDK_VERSION__", api_level);
        api.defineCMacro("__ANDROID_API__", api_level);
        api.defineCMacro("_Nonnull", "");
        api.defineCMacro("_Nullable", "");
        api.defineCMacro("_Null_unspecified", "");
        if (androidNdkSysroot(b, target.result.cpu.arch)) |paths| {
            api.addSystemIncludePath(.{ .cwd_relative = paths.arch_include });
            api.addSystemIncludePath(.{ .cwd_relative = paths.include });
        }
    }
    module.addImport("tree_sitter_api", api.createModule());

    module.link_libc = true;
    module.addIncludePath(b.path("vendor/tree-sitter/lib/include"));
    module.addIncludePath(b.path("vendor/tree-sitter/lib/src"));
    module.addCSourceFile(.{
        .file = b.path("vendor/tree-sitter/lib/src/lib.c"),
        .flags = c_flags,
    });
    module.addIncludePath(b.path("vendor/tree-sitter-typescript/typescript/src"));
    module.addIncludePath(b.path("vendor/tree-sitter-typescript/tsx/src"));
    module.addIncludePath(b.path("vendor/tree-sitter-javascript/src"));
    module.addIncludePath(b.path("vendor/tree-sitter-json/src"));
    module.addCSourceFile(.{
        .file = b.path("vendor/tree-sitter-javascript/src/parser.c"),
        .flags = c_flags,
    });
    module.addCSourceFile(.{
        .file = b.path("vendor/tree-sitter-javascript/src/scanner.c"),
        .flags = c_flags,
    });
    module.addCSourceFile(.{
        .file = b.path("vendor/tree-sitter-json/src/parser.c"),
        .flags = c_flags,
    });
    module.addCSourceFile(.{
        .file = b.path("vendor/tree-sitter-typescript/typescript/src/parser.c"),
        .flags = c_flags,
    });
    module.addCSourceFile(.{
        .file = b.path("vendor/tree-sitter-typescript/typescript/src/scanner.c"),
        .flags = c_flags,
    });
    module.addCSourceFile(.{
        .file = b.path("vendor/tree-sitter-typescript/tsx/src/parser.c"),
        .flags = c_flags,
    });
    module.addCSourceFile(.{
        .file = b.path("vendor/tree-sitter-typescript/tsx/src/scanner.c"),
        .flags = c_flags,
    });
}

const AndroidSysrootPaths = struct {
    include: []const u8,
    arch_include: []const u8,
};

fn androidNdkSysroot(b: *std.Build, arch: std.Target.Cpu.Arch) ?AndroidSysrootPaths {
    const ndk = envVar(b, "ANDROID_NDK_HOME") orelse return null;
    const host_tag = switch (b.graph.host.result.os.tag) {
        .linux => "linux-x86_64",
        .macos => "darwin-x86_64",
        else => return null,
    };
    const triple = switch (arch) {
        .aarch64 => "aarch64-linux-android",
        .x86_64 => "x86_64-linux-android",
        .arm => "arm-linux-androideabi",
        .x86 => "i686-linux-android",
        else => return null,
    };
    const include = b.pathJoin(&.{ ndk, "toolchains", "llvm", "prebuilt", host_tag, "sysroot", "usr", "include" });
    return .{
        .include = include,
        .arch_include = b.pathJoin(&.{ include, triple }),
    };
}

/// Zig 0.17 caches the build configuration without hashing the environment;
/// opt out when reading ANDROID_NDK_HOME (Android targets only).
fn envVar(b: *std.Build, name: []const u8) ?[]const u8 {
    b.graph.poisonCache();
    return b.graph.environ_map.get(name);
}
