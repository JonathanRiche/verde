//! Shared fff-c build helpers. No desktop runtime or GUI dependency.
const std = @import("std");

pub fn build(_: *std.Build) void {}

/// Translate `fff.h` for Zig callers (Zig 0.17 removed `@cImport`). Import the
/// result as `fff_c` from every root that compiles `workspace/file_search.zig`.
pub fn addFffCModule(
    b: *std.Build,
    fff_root: std.Build.LazyPath,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
) *std.Build.Module {
    const translate = b.addTranslateC(.{
        .root_source_file = fff_root.path(b, "crates/fff-c/include/fff.h"),
        .target = target,
        .optimize = optimize,
    });
    return translate.createModule();
}

/// Build the vendored C ABI library with the shared release/toolchain settings.
pub fn addFffBuild(
    b: *std.Build,
    fff_root: std.Build.LazyPath,
    target: std.Build.ResolvedTarget,
    cargo_target: ?[]const u8,
) *std.Build.Step.Run {
    const build_fff = b.addSystemCommand(&.{"cargo"});
    const cross_compiling_windows = target.result.os.tag == .windows and
        b.graph.host.result.os.tag != .windows;
    // Cargo's rustc subcommand scopes the SONAME linker argument to fff-c;
    // dependency build scripts and the Windows/macOS link paths stay unchanged.
    const cargo_subcommand = if (target.result.os.tag == .linux)
        "rustc"
    else
        envVar(b, "VERDE_FFF_CARGO_SUBCOMMAND") orelse
            if (cross_compiling_windows) "zigbuild" else "build";
    build_fff.addArg(cargo_subcommand);
    build_fff.addArgs(&.{
        "--quiet",
        "--release",
        "--package",
        "fff-c",
        "--features",
        "zlob",
    });
    if (cargo_target) |value| build_fff.addArgs(&.{ "--target", value });
    if (target.result.os.tag == .linux) {
        build_fff.addArgs(&.{ "--", "-C", "link-arg=-Wl,-soname,libfff_c.so" });
    }
    if (target.result.os.tag == .windows) {
        // The vendored crate tracks `stable`, which would otherwise move under
        // release builds. Pin the Windows ABI/toolchain lane explicitly while
        // retaining an escape hatch for deliberate toolchain upgrades.
        build_fff.setEnvironmentVariable(
            "RUSTUP_TOOLCHAIN",
            envVar(b, "VERDE_FFF_RUST_TOOLCHAIN") orelse "1.95.0",
        );
    }
    if (cross_compiling_windows and target.result.abi == .gnu) {
        const toolchain_bin = b.root.joinString(
            b.allocator,
            b.pathJoin(&.{ "..", "..", "scripts", "dev", "windows-toolchain-bin" }),
        ) catch @panic("OOM");
        // Zig 0.17 dropped Run.addPathDir; prepend the wrapper directory to PATH.
        build_fff.setEnvironmentVariable("PATH", if (envVar(b, "PATH")) |path|
            b.fmt("{s}{c}{s}", .{ toolchain_bin, std.Io.Dir.path.delimiter, path })
        else
            toolchain_bin);
        build_fff.setEnvironmentVariable(
            "ZIG",
            b.pathJoin(&.{ toolchain_bin, "verde-zig-windows-gnu" }),
        );
        build_fff.setEnvironmentVariable("VERDE_REAL_ZIG", b.graph.zig_exe);

        // Zig deliberately rejects time macros for cross-Windows C builds.
        // Mimalloc embeds them in a diagnostic string, so anchor their value to
        // SOURCE_DATE_EPOCH and permit that deterministic expansion.
        build_fff.setEnvironmentVariable(
            "SOURCE_DATE_EPOCH",
            envVar(b, "SOURCE_DATE_EPOCH") orelse "0",
        );
        const reproducible_cflags = "-Wno-error=date-time";
        build_fff.setEnvironmentVariable(
            "CFLAGS_x86_64_pc_windows_gnu",
            if (envVar(b, "CFLAGS_x86_64_pc_windows_gnu")) |value|
                b.fmt("{s} {s}", .{ value, reproducible_cflags })
            else
                reproducible_cflags,
        );
    }
    build_fff.setCwd(fff_root);
    return build_fff;
}

/// Link an artifact to a target-matched fff-c library.
pub fn addFffLink(
    compile: *std.Build.Step.Compile,
    target_os: std.Target.Os.Tag,
    library_dir: []const u8,
    import_library: ?[]const u8,
) void {
    if (target_os == .windows) {
        if (import_library) |path| {
            compile.root_module.addObjectFile(.{ .cwd_relative = path });
            return;
        }
    }
    compile.root_module.addLibraryPath(.{ .cwd_relative = library_dir });
    compile.root_module.linkSystemLibrary("fff_c", .{});
}

/// Return the Rust target triple for a supported Windows ABI.
pub fn windowsRustTarget(target: std.Target) ?[]const u8 {
    if (target.os.tag != .windows) return null;
    return switch (target.cpu.arch) {
        .x86_64 => switch (target.abi) {
            .gnu => "x86_64-pc-windows-gnu",
            .msvc => "x86_64-pc-windows-msvc",
            else => null,
        },
        .aarch64 => switch (target.abi) {
            .gnu => "aarch64-pc-windows-gnullvm",
            .msvc => "aarch64-pc-windows-msvc",
            else => null,
        },
        else => null,
    };
}

/// Locate the default Windows import library for the selected ABI.
pub fn defaultWindowsFffImportLibrary(
    b: *std.Build,
    target: std.Target,
    library_dir: []const u8,
) ?[]const u8 {
    if (target.os.tag != .windows) return null;
    return b.pathJoin(&.{ library_dir, switch (target.abi) {
        .msvc => "fff_c.dll.lib",
        else => "libfff_c.dll.a",
    } });
}

/// Return the library filename installed beside each executable.
pub fn fffRuntimeName(target_os: std.Target.Os.Tag) []const u8 {
    return switch (target_os) {
        .windows => "fff_c.dll",
        .macos => "libfff_c.dylib",
        else => "libfff_c.so",
    };
}

/// Zig 0.17 caches the build configuration without hashing the environment,
/// so a cached configuration would keep stale values. Reading the environment
/// therefore opts this build out of that cache, matching Zig 0.16 where
/// `build()` always ran.
fn envVar(b: *std.Build, name: []const u8) ?[]const u8 {
    b.graph.poisonCache();
    return b.graph.environ_map.get(name);
}
