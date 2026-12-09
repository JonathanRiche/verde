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
        // The header translator does not set the NDK API macro and cannot
        // represent bionic's nullability/fortify overloads. These only affect
        // header translation, not the separately compiled C runtime.
        const api_level = b.fmt("{d}", .{target.result.os.version_range.linux.android});
        api.defineCMacro("__ANDROID_MIN_SDK_VERSION__", api_level);
        api.defineCMacro("__ANDROID_API__", api_level);
        api.addCFlags(&.{"-U_FORTIFY_SOURCE"});
        api.defineCMacro("_Nonnull", "");
        api.defineCMacro("_Nullable", "");
        api.defineCMacro("_Null_unspecified", "");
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
