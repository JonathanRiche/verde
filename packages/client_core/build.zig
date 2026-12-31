//! Build graph for the Verde mobile client core (`libverde_client`).
//!
//! Steps:
//! - `test`: Zig unit tests plus a C smoke test of `include/verde_client.h`
//!   against the host shared library.
//! - `android-libs`: `libverde_client.so` for arm64-v8a and x86_64 against the
//!   NDK sysroot (`ANDROID_NDK_HOME` or `-Dandroid-ndk`), installed to
//!   `zig-out/lib/android/<abi>/` and checked for allowed NEEDED entries.
//! - `ios-xcframework`: device + simulator arm64 static libraries packaged
//!   as `zig-out/lib/VerdeClient.xcframework` (macOS with Xcode).

const std = @import("std");
const zon = @import("build.zig.zon");

const lib_name = "verde_client";
/// Matches the Android app's minSdk (Android 10).
const android_api_level: u32 = 29;
/// Android 15+ devices may use 16 KB pages; Play requires aligned segments.
const android_page_size: u64 = 16 * 1024;

const AndroidAbi = struct {
    /// Directory name under `jniLibs/`.
    name: []const u8,
    arch: std.Target.Cpu.Arch,
    /// NDK sysroot triple directory.
    triple: []const u8,
};

const android_abis = [_]AndroidAbi{
    .{ .name = "arm64-v8a", .arch = .aarch64, .triple = "aarch64-linux-android" },
    .{ .name = "x86_64", .arch = .x86_64, .triple = "x86_64-linux-android" },
};

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const ndk_option = b.option([]const u8, "android-ndk", "Android NDK root (default: $ANDROID_NDK_HOME)");
    const test_filters = b.option([]const []const u8, "test-filter", "Compile and run matching unit tests (repeatable); test still runs the C ABI smoke test") orelse &.{};

    const options = b.addOptions();
    options.addOption([:0]const u8, "version", zon.version);
    options.addOption(bool, "jvm_jni", false);

    addModelSteps(b, options);
    addIosSteps(b, optimize, options);
    const headless = b.createModule(.{
        .root_source_file = b.path("../headless/src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    const remote = b.addModule("verde_remote", .{
        .root_source_file = b.path("src/shared/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "headless", .module = headless }},
    });
    addTestStep(b, target, optimize, options, remote, test_filters);
    addContractStep(b, target, optimize, options);
    addAndroidStep(b, optimize, options, ndk_option orelse envVar(b, "ANDROID_NDK_HOME"));
    addJvmStep(b, optimize);
}

/// D-11: a build-host library with the same JNI entry points, loaded only by the
/// Android app's JVM unit tests (`zig-out/lib/jvm/`). Never packaged into an APK.
fn addJvmStep(b: *std.Build, optimize: std.builtin.OptimizeMode) void {
    const jvm_step = b.step("jvm-lib", "Build the host libverde_client with JNI exports for JVM unit tests");
    const options = b.addOptions();
    options.addOption([:0]const u8, "version", zon.version);
    options.addOption(bool, "jvm_jni", true);
    const lib = addCoreLibrary(b, createCoreModule(b, b.graph.host, optimize, options));
    const install = b.addInstallArtifact(lib, .{ .dest_dir = .{ .override = .{ .custom = "lib/jvm" } } });
    jvm_step.dependOn(&install.step);
}

fn addTestStep(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    options: *std.Build.Step.Options,
    remote: *std.Build.Module,
    test_filters: []const []const u8,
) void {
    const test_step = b.step("test", "Run unit tests and the C ABI smoke test");
    const unit_step = b.step("unit-test", "Run unit tests only (use test for C ABI smoke coverage)");
    test_step.dependOn(unit_step);
    const remote_tests = b.addTest(.{ .root_module = remote, .use_llvm = true, .filters = test_filters });
    unit_step.dependOn(&b.addRunArtifact(remote_tests).step);

    const unit_tests = b.addTest(.{
        .root_module = createCoreModule(b, target, optimize, options),
        .use_llvm = true,
        .filters = test_filters,
    });
    const run_unit_tests = b.addRunArtifact(unit_tests);
    // The allowlist audit parses `src/`; run from the package root regardless
    // of where `zig build` was invoked.
    run_unit_tests.setCwd(b.path("."));
    unit_step.dependOn(&run_unit_tests.step);

    const host_lib = addCoreLibrary(b, createCoreModule(b, target, optimize, options));
    const smoke_module = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    smoke_module.addIncludePath(b.path("include"));
    smoke_module.addCSourceFile(.{ .file = b.path("tests/abi_smoke.c"), .flags = &.{ "-std=c11", "-Wall", "-Werror" } });
    smoke_module.linkLibrary(host_lib);
    const smoke = b.addExecutable(.{ .name = "abi_smoke", .root_module = smoke_module, .use_llvm = true });
    const run_smoke = b.addRunArtifact(smoke);
    run_smoke.addArg(zon.version);
    run_smoke.expectExitCode(0);
    test_step.dependOn(&run_smoke.step);

    const fmt_check = b.addFmt(.{ .paths = b.pathList(&.{ "src", "build.zig", "build.zig.zon" }), .check = true });
    unit_step.dependOn(&fmt_check.step);
}

/// K-14: the real core against a temporary daemon and verde-web. Kept out of
/// `test` so the fast unit suite never builds or spawns runtime processes.
fn addContractStep(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    options: *std.Build.Step.Options,
) void {
    const contract_step = b.step("contract", "Run the core contract suite against a temporary daemon and verde-web");
    if (b.graph.host.result.os.tag != .linux) {
        contract_step.dependOn(&b.addFail("contract runs on Linux build hosts only").step);
        return;
    }
    // The suite embeds the staged executable paths at configure time, but Zig
    // 0.17 resolves the install prefix only at make time, so stage under the
    // package's own zig-out regardless of `--prefix`.
    const prefix = b.root.joinString(b.allocator, b.pathJoin(&.{ "zig-out", "contract" })) catch @panic("OOM");
    const builds = [_]struct { dir: []const u8, args: []const []const u8 }{
        .{ .dir = "../daemon", .args = &.{"daemon-exe"} },
        .{ .dir = "../web_app", .args = &.{"install"} },
    };
    const contract_options = b.addOptions();
    contract_options.addOption([]const u8, "daemon_exe", b.pathJoin(&.{ prefix, "bin", "verde-daemon" }));
    contract_options.addOption([]const u8, "web_exe", b.pathJoin(&.{ prefix, "bin", "verde-web" }));

    const module = createCoreModule(b, target, optimize, options);
    module.root_source_file = b.path("src/contract_test.zig");
    module.addOptions("contract_options", contract_options);
    // Imported core files carry their own unit tests; those belong to `test`.
    const suite = b.addTest(.{ .name = "contract", .root_module = module, .use_llvm = true, .filters = &.{"K-14 contract"} });
    const run = b.addRunArtifact(suite);
    run.has_side_effects = true;
    for (builds) |item| {
        const build_cmd = b.addSystemCommand(&.{ b.graph.zig_exe, "build" });
        build_cmd.addArgs(item.args);
        build_cmd.addArgs(&.{ "--release=safe", "--prefix", prefix });
        build_cmd.setCwd(b.path(item.dir));
        build_cmd.has_side_effects = true;
        run.step.dependOn(&build_cmd.step);
    }
    contract_step.dependOn(&run.step);
}

fn addAndroidStep(
    b: *std.Build,
    optimize: std.builtin.OptimizeMode,
    options: *std.Build.Step.Options,
    ndk_root: ?[]const u8,
) void {
    const android_step = b.step("android-libs", "Build libverde_client.so for Android arm64-v8a and x86_64");
    const ndk = ndk_root orelse {
        android_step.dependOn(&b.addFail("android-libs needs the Android NDK: set ANDROID_NDK_HOME or pass -Dandroid-ndk=<path>").step);
        return;
    };
    const host_tag = switch (b.graph.host.result.os.tag) {
        .linux => "linux-x86_64",
        .macos => "darwin-x86_64",
        else => {
            android_step.dependOn(&b.addFail("android-libs supports Linux and macOS build hosts only").step);
            return;
        },
    };
    const prebuilt = b.pathJoin(&.{ ndk, "toolchains", "llvm", "prebuilt", host_tag });
    const sysroot = b.pathJoin(&.{ prebuilt, "sysroot" });
    const readelf = b.pathJoin(&.{ prebuilt, "bin", "llvm-readelf" });
    const libc_files = b.addWriteFiles();

    for (android_abis) |abi| {
        const target = b.resolveTargetQuery(.{
            .cpu_arch = abi.arch,
            .os_tag = .linux,
            .abi = .android,
            .android_api_level = android_api_level,
        });
        const lib = addCoreLibrary(b, createCoreModule(b, target, optimize, options));
        lib.setLibCFile(libc_files.add(
            b.fmt("libc-{s}.txt", .{abi.triple}),
            androidLibcFile(b, sysroot, abi.triple),
        ));
        lib.root_module.addLibraryPath(.{ .cwd_relative = b.pathJoin(&.{ sysroot, "usr/lib", abi.triple, "29" }) });
        lib.link_z_max_page_size = android_page_size;
        lib.link_z_common_page_size = android_page_size;

        const install = b.addInstallArtifact(lib, .{
            .dest_dir = .{ .override = .{ .custom = b.fmt("lib/android/{s}", .{abi.name}) } },
        });
        android_step.dependOn(&install.step);

        const check = b.addSystemCommand(&.{"bash"});
        check.addFileArg(b.path("scripts/check-android-lib.sh"));
        check.addArg(readelf);
        check.addFileArg(lib.getEmittedBin());
        check.setName(b.fmt("check {s} {s}", .{ lib_name, abi.name }));
        check.expectExitCode(0);
        android_step.dependOn(&check.step);
    }
}

/// SDK discovery and packaging run only when explicitly requested, so host
/// tests and Android builds do not require Xcode (even on macOS).
fn addIosSteps(b: *std.Build, optimize: std.builtin.OptimizeMode, options: *std.Build.Step.Options) void {
    const package_step = b.step("ios-xcframework", "Package the iOS device and simulator libraries (requires Xcode)");
    const package = b.addSystemCommand(&.{"bash"});
    package.addFileArg(b.path("scripts/build-ios-xcframework.sh"));
    package.addArg(b.graph.zig_exe);
    package.addArg(@tagName(optimize));
    package.addDirectoryArg2(.{ .relative = .{ .base = .deployed_prefix } }, .{ .make_absolute = true });
    package.setCwd(b.path("."));
    package_step.dependOn(&package.step);

    // The packaging script supplies the SDKs discovered by xcrun. Keeping the
    // libraries in the build graph shares core module wiring with other targets.
    const libs_step = b.step("ios-libs", "Build iOS static libraries with explicit SDK paths");
    const device_sdk = b.option([]const u8, "ios-sdk", "iPhoneOS SDK path");
    const simulator_sdk = b.option([]const u8, "ios-simulator-sdk", "iPhoneSimulator SDK path");
    if (device_sdk == null or simulator_sdk == null) {
        libs_step.dependOn(&b.addFail("ios-libs needs -Dios-sdk and -Dios-simulator-sdk; use ios-xcframework for automatic discovery").step);
        return;
    }
    const slices = .{
        .{ "device", std.Target.Abi.none, device_sdk.? },
        .{ "simulator", std.Target.Abi.simulator, simulator_sdk.? },
    };
    inline for (slices) |slice| {
        const target = b.resolveTargetQuery(.{
            .cpu_arch = .aarch64,
            .os_tag = .ios,
            .abi = slice[1],
            .os_version_min = .{ .semver = .{ .major = 17, .minor = 0, .patch = 0 } },
        });
        const module = createCoreModule(b, target, optimize, options);
        // C source and @cImport include paths are module-local. Tree-sitter's
        // transitive module needs the same device/simulator SDK as the core.
        for (module.getGraph().modules) |dependency| {
            dependency.addSystemIncludePath(.{ .cwd_relative = b.pathJoin(&.{ slice[2], "usr/include" }) });
            dependency.addSystemFrameworkPath(.{ .cwd_relative = b.pathJoin(&.{ slice[2], "System/Library/Frameworks" }) });
        }
        module.addLibraryPath(.{ .cwd_relative = b.pathJoin(&.{ slice[2], "usr/lib" }) });
        const lib = b.addLibrary(.{
            .name = lib_name,
            .linkage = .static,
            .root_module = module,
            .use_llvm = true,
            // Zig 0.16 rejects LLD for Mach-O, including static archives.
            .use_lld = false,
        });
        // Swift's linker does not supply Zig's f128 JSON-decoding helpers.
        // Ship compiler-rt inside each self-contained static archive.
        lib.bundle_compiler_rt = true;
        const install = b.addInstallArtifact(lib, .{
            .dest_dir = .{ .override = .{ .custom = "lib/ios/" ++ slice[0] } },
        });
        libs_step.dependOn(&install.step);
    }
}

fn createCoreModule(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    options: *std.Build.Step.Options,
) *std.Build.Module {
    const module = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    const headless = b.createModule(.{ .root_source_file = b.path("../headless/src/root.zig"), .target = target, .optimize = optimize });
    const remote = b.createModule(.{ .root_source_file = b.path("src/shared/root.zig"), .target = target, .optimize = optimize, .imports = &.{.{ .name = "headless", .module = headless }} });
    // Same upstream pin as desktop; pure Zig paths keep mobile free of C++ runtime dependencies.
    const ghostty = b.dependency("ghostty", .{ .target = target, .optimize = optimize, .@"app-runtime" = .none, .@"emit-lib-vt" = true, .simd = false, .@"emit-xcframework" = false });
    module.addImport("ghostty-vt", ghostty.module("ghostty-vt"));
    module.addImport("verde_remote", remote);
    module.addImport("headless", headless);
    const markdown = b.dependency("zig_markdown", .{ .target = target, .optimize = optimize });
    const dif = b.dependency("zig_dif", .{ .target = target, .optimize = optimize });
    module.addImport("zig_markdown", markdown.module("zig_markdown"));
    module.addImport("zig_dif", dif.module("zig_dif"));
    if (target.result.abi.isAndroid()) module.linkSystemLibrary("log", .{});
    module.addOptions("build_options", options);
    return module;
}

/// Shared library with an unversioned soname, built with LLVM (the
/// self-hosted x86 backend miscompiles Verde code).
fn addCoreLibrary(b: *std.Build, module: *std.Build.Module) *std.Build.Step.Compile {
    const lib = b.addLibrary(.{
        .name = lib_name,
        .linkage = .dynamic,
        .root_module = module,
        .use_llvm = true,
    });
    // Zig 0.16's LLD cannot link Mach-O, including the native macOS test library.
    lib.use_lld = lib.rootModuleTarget().ofmt != .macho;
    return lib;
}

/// Zig libc installation file pointing at the NDK's bionic headers and the
/// API-level crt objects / stub libraries. Zig 0.17 requires `cc_dir` for
/// Linux-kernel targets (crtbegin/crtend); the NDK ships them in `crt_dir`.
fn androidLibcFile(b: *std.Build, sysroot: []const u8, triple: []const u8) []const u8 {
    return b.fmt(
        \\include_dir={s}/usr/include
        \\sys_include_dir={s}/usr/include/{s}
        \\crt_dir={s}/usr/lib/{s}/{d}
        \\msvc_lib_dir=
        \\kernel32_lib_dir=
        \\cc_dir={s}/usr/lib/{s}/{d}
        \\darwin_sdk_dir=
        \\
    , .{ sysroot, sysroot, triple, sysroot, triple, android_api_level, sysroot, triple, android_api_level });
}

/// Reflection runs at comptime; generated cache files are compared without touching sources.
fn addModelSteps(b: *std.Build, options: *std.Build.Step.Options) void {
    // Use the core's module wiring so registry entries can refer to shared types.
    const module = createCoreModule(b, b.graph.host, .safe, options);
    module.root_source_file = b.path("src/generate_models.zig");
    const generator = b.addExecutable(.{ .name = "generate-models", .root_module = module, .use_llvm = true });
    const kotlin_run = b.addRunArtifact(generator);
    kotlin_run.addArg("kotlin");
    const kotlin = kotlin_run.captureStdOut(.{});
    const swift_run = b.addRunArtifact(generator);
    swift_run.addArg("swift");
    const swift = swift_run.captureStdOut(.{});
    for ([_][]const u8{ "generate", "check" }) |mode| {
        const run = b.addSystemCommand(&.{"bash"});
        run.addFileArg(b.path("scripts/models.sh"));
        run.addArg(mode);
        run.addFileArg(kotlin);
        run.addArg(b.root.joinString(b.allocator, "../mobile_android/app/src/main/java/dev/verdeai/core/CoreModels.kt") catch @panic("OOM"));
        run.addFileArg(swift);
        run.addArg(b.root.joinString(b.allocator, "../mobile_ios/App/CoreModels.swift") catch @panic("OOM"));
        run.has_side_effects = true;
        b.step(b.fmt("models-{s}", .{mode}), b.fmt("{s} committed Kotlin and Swift models", .{mode})).dependOn(&run.step);
    }
    const gen_kotlin = b.addSystemCommand(&.{"bash"});
    gen_kotlin.addFileArg(b.path("scripts/models.sh"));
    gen_kotlin.addArg("generate");
    gen_kotlin.addFileArg(kotlin);
    gen_kotlin.addArg(b.root.joinString(b.allocator, "../mobile_android/app/src/main/java/dev/verdeai/core/CoreModels.kt") catch @panic("OOM"));
    gen_kotlin.has_side_effects = true;
    b.step("models-generate-kotlin", "generate committed Kotlin models only").dependOn(&gen_kotlin.step);
}

/// Zig 0.17 caches the build configuration without hashing the environment,
/// so a cached configuration would keep stale values. Reading the environment
/// therefore opts this build out of that cache, matching Zig 0.16 where
/// `build()` always ran.
fn envVar(b: *std.Build, name: []const u8) ?[]const u8 {
    b.graph.poisonCache();
    return b.graph.environ_map.get(name);
}
