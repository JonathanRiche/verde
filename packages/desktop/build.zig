const std = @import("std");
const fff = @import("fff_build");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const version = b.option([]const u8, "version", "Version embedded in the desktop binaries") orelse
        envVar(b, "VERDE_VERSION") orelse
        "0.0.0";
    if (!isValidVersion(version)) {
        @panic("version must start with an ASCII letter or digit and contain only letters, digits, dot, underscore, plus, and dash");
    }
    const version_z: [:0]const u8 = b.allocator.dupeSentinel(u8, version, 0) catch @panic("OOM");
    const test_filters = testFilters(b);
    const ui_debug = b.option(bool, "ui-debug", "Show the desktop UI debug window") orelse false;
    const dev_trace = b.option(bool, "dev-trace", "Compile GUI flow-trace log lines (frame, RPC, paste, refresh breadcrumbs); dev builds only") orelse false;
    const browser_backend = b.option(BrowserBackendKind, "browser-backend", "Browser backend: native_webview or stub") orelse .native_webview;
    // Off by default: distros are dropping wpebackend-fdo and WPE's legacy libwpe
    // API (Arch's wpewebkit 2.54), and releases already ship without it.
    const browser_linux_fdo = b.option(bool, "browser-linux-fdo", "Linux browser helper: include the legacy wpebackend-fdo + EGL/GLES backend (VERDE_BROWSER_LINUX_BACKEND=fdo)") orelse false;
    const terminal_backend = b.option(bool, "terminal_backend", "Enable the native terminal backend") orelse true;
    const local_ipc = b.option(bool, "local_ipc", "Enable the local live-control IPC backend") orelse true;
    const windows_integrations = b.option(bool, "windows_integrations", "Enable native Windows shell/clipboard/application integrations") orelse
        (target.result.os.tag == .windows);
    const build_fff_enabled = b.option(bool, "build-fff", "Build the vendored fff-c library with Cargo") orelse true;
    const fff_cargo_target = b.option([]const u8, "fff-cargo-target", "Rust target triple used to build fff-c") orelse
        envVar(b, "VERDE_FFF_CARGO_TARGET") orelse
        fff.windowsRustTarget(target.result);
    const fff_target_dir = if (fff_cargo_target) |cargo_target|
        b.pathJoin(&.{ "../../vendor/fff/target", cargo_target, "release" })
    else
        b.pathJoin(&.{ "../../vendor/fff/target", "release" });
    const fff_lib_dir = b.option([]const u8, "fff-lib-dir", "Directory containing the fff-c link library") orelse
        envVar(b, "VERDE_FFF_LIB_DIR") orelse
        fff_target_dir;
    const fff_import_lib = b.option([]const u8, "fff-import-lib", "Exact fff-c import library for Windows builds") orelse
        envVar(b, "VERDE_FFF_IMPORT_LIB") orelse
        fff.defaultWindowsFffImportLibrary(b, target.result, fff_lib_dir);
    const fff_runtime_lib = b.option([]const u8, "fff-runtime-lib", "Path to the fff-c runtime library to install") orelse
        envVar(b, "VERDE_FFF_RUNTIME_LIB") orelse
        b.pathJoin(&.{ fff_lib_dir, fff.fffRuntimeName(target.result.os.tag) });
    const webview2_include_dir = b.option([]const u8, "webview2-include-dir", "Directory containing WebView2.h") orelse
        envVar(b, "WEBVIEW2_INCLUDE_DIR");
    const webview2_loader_lib = b.option([]const u8, "webview2-loader-lib", "Exact WebView2 loader import library") orelse
        envVar(b, "WEBVIEW2_LOADER_LIB");
    const webview2_loader_dll = b.option([]const u8, "webview2-loader-dll", "Path to WebView2Loader.dll to install beside the executable") orelse
        envVar(b, "WEBVIEW2_LOADER_DLL");
    const fff_root = b.path("../../vendor/fff");
    const fff_c_module = fff.addFffCModule(b, fff_root, target, optimize);

    if (target.result.os.tag == .windows and (!terminal_backend or !local_ipc or !windows_integrations)) {
        @panic("installable Windows builds require -Dterminal_backend=true -Dlocal_ipc=true -Dwindows_integrations=true");
    }

    const zig_dif = b.dependency("zig_dif", .{
        .target = target,
        .optimize = optimize,
    });
    const zig_markdown = b.dependency("zig_markdown", .{
        .target = target,
        .optimize = optimize,
    });
    const palette = b.dependency("palette", .{
        .target = target,
        .optimize = optimize,
    });
    const ghostty = b.dependency("ghostty", .{
        .target = target,
        .optimize = optimize,
        .@"app-runtime" = .none,
        .@"emit-lib-vt" = true,
        .@"emit-xcframework" = false,
    });
    const zqlite = b.dependency("zqlite", .{
        .target = target,
        .optimize = optimize,
    });
    const palette_module = palette.module("palette");
    // GUI-free protocol core. Linked into the session daemon for core.* methods;
    // headless-test runs this package alone with no Palette/Ghostty deps.
    const toml_module = b.dependency("toml", .{ .target = target, .optimize = optimize }).module("toml");
    const headless_module = b.createModule(.{
        .root_source_file = b.path("../headless/src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    const remote_module = b.createModule(.{
        .root_source_file = b.path("../client_core/src/shared/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "headless", .module = headless_module }},
    });
    // The phone's rule for which text in a message opens as a file, for the
    // daemon only; the GUI renders markdown itself.
    const render_markdown_module = b.createModule(.{
        .root_source_file = b.path("../client_core/src/render_markdown.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "verde_remote", .module = remote_module },
            .{ .name = "zig_markdown", .module = zig_markdown.module("zig_markdown") },
        },
    });
    const web_gateway_paired_clients_module = b.createModule(.{
        .root_source_file = b.path("../web_app/src/paired_clients.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "headless", .module = headless_module }},
    });
    // Browser contract tests use a narrower module root than the full app, so
    // portable platform helpers must be explicit imports instead of escaping it.
    const platform_runtime_module = b.createModule(.{
        .root_source_file = b.path("src/platform/runtime.zig"),
        .target = target,
        .optimize = optimize,
    });
    const platform_windows_known_folders_module = b.createModule(.{
        .root_source_file = b.path("src/platform/windows/known_folders.zig"),
        .target = target,
        .optimize = optimize,
    });
    const platform_paths_module = b.createModule(.{
        .root_source_file = b.path("src/platform/paths.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "platform_windows_known_folders", .module = platform_windows_known_folders_module },
        },
    });
    const loop_wakeup_module = b.createModule(.{
        .root_source_file = b.path("src/runtime/loop_wakeup.zig"),
        .target = target,
        .optimize = optimize,
    });
    // Opt-in native composition supplied by a separately maintained build.
    // Default artifacts have no external source, payload or system dependency.
    const integration_source = envVar(b, "VERDE_RUNTIME_INTEGRATION_SOURCE");
    const build_options = b.addOptions();
    build_options.addOption([:0]const u8, "version", version_z);
    build_options.addOption(bool, "ui_debug", ui_debug);
    build_options.addOption(bool, "dev_trace", dev_trace);
    build_options.addOption(BrowserBackendKind, "browser_backend", browser_backend);
    build_options.addOption(bool, "terminal_backend", terminal_backend);
    build_options.addOption(bool, "local_ipc", local_ipc);
    build_options.addOption(bool, "windows_integrations", windows_integrations);
    const build_options_module = build_options.createModule();
    // The standalone daemon only needs build metadata along the daemon and
    // daemon-owned MCP paths. Unreached CLI declarations stay lazy.
    const daemon_build_options = b.addOptions();
    daemon_build_options.addOption([:0]const u8, "version", version_z);
    const daemon_build_options_module = daemon_build_options.createModule();
    const version_stamp = b.addWriteFiles().add("BUILD_VERSION", b.fmt("{s}\n", .{version}));
    b.getInstallStep().dependOn(&b.addInstallFileWithDir(
        version_stamp,
        .{ .custom = "share/verde" },
        "BUILD_VERSION",
    ).step);
    // Invoke Bun directly so native Windows builds do not require Git Bash.
    const build_inspector_bundle = b.addSystemCommand(&.{
        "bun",
        "build",
        "src/entry-embed.ts",
        "--target=browser",
        "--format=iife",
        "--outfile",
    });
    build_inspector_bundle.setCwd(b.path("../browser_extensions/inspector"));
    build_inspector_bundle.addFileInput(b.path("../browser_extensions/inspector/src/entry-embed.ts"));
    build_inspector_bundle.addFileInput(b.path("../browser_extensions/inspector/src/inspector.ts"));
    build_inspector_bundle.addFileInput(b.path("../browser_extensions/inspector/src/types.ts"));
    const inspector_bundle_output = build_inspector_bundle.addOutputFileArg("inspector.js");
    // ZLS captures its build runner's stdout as JSON, so keep Bun's status
    // output from contaminating the build configuration stream.
    _ = build_inspector_bundle.captureStdOut(.{});

    const inspector_bundle_files = b.addWriteFiles();
    _ = inspector_bundle_files.addCopyFile(
        inspector_bundle_output,
        "inspector.js",
    );
    const inspector_bundle_module = b.createModule(.{
        .root_source_file = inspector_bundle_files.add("inspector_bundle.zig",
            \\pub const bundle = @embedFile("inspector.js");
            \\
        ),
    });

    const build_provider_bridge = b.addSystemCommand(&.{
        "bun",
        "build",
        "src/providers/provider_bridge.ts",
        "--target=node",
        "--outfile",
    });
    const provider_bridge_output = build_provider_bridge.addOutputFileArg("provider_bridge.mjs");
    build_provider_bridge.setCwd(b.path("."));
    build_provider_bridge.addFileInput(b.path("src/providers/provider_bridge.ts"));
    // The bundle inlines @anthropic-ai/claude-agent-sdk from the root
    // node_modules; key the cache on the root manifests so an SDK bump
    // rebuilds provider_bridge.mjs instead of reusing the stale bundle.
    build_provider_bridge.addFileInput(b.path("../../package.json"));
    build_provider_bridge.addFileInput(b.path("../../package-lock.json"));
    build_provider_bridge.addFileInput(b.path("../../bun.lock"));
    const install_provider_bridge = b.addInstallFileWithDir(
        provider_bridge_output,
        .{ .custom = "share/verde" },
        "provider_bridge.mjs",
    );
    b.getInstallStep().dependOn(&install_provider_bridge.step);

    const daemon_exe = b.addExecutable(.{
        .name = "verde-daemon",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/daemon_main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "build_options", .module = daemon_build_options_module },
                .{ .name = "ghostty-vt", .module = ghostty.module("ghostty-vt") },
                .{ .name = "headless", .module = headless_module },
                .{ .name = "verde_remote", .module = remote_module },
                .{ .name = "render_markdown", .module = render_markdown_module },
                .{ .name = "toml", .module = toml_module },
                .{ .name = "platform_paths", .module = platform_paths_module },
                .{ .name = "platform_runtime", .module = platform_runtime_module },
                .{ .name = "platform_windows_known_folders", .module = platform_windows_known_folders_module },
                .{ .name = "zqlite", .module = zqlite.module("zqlite") },
            },
        }),
    });
    daemon_exe.build_id = .sha1;
    daemon_exe.each_lib_rpath = false;
    daemon_exe.root_module.link_libc = true;
    useLibcLinker(daemon_exe);
    if (target.result.os.tag == .linux) {
        // forkpty(3), used by daemon-owned PTY sessions, lives in libutil on
        // Linux. No Palette, browser helper, fonts, or desktop entrypoint
        // participates in this executable.
        daemon_exe.root_module.linkSystemLibrary("util", .{});
    } else if (target.result.os.tag == .windows) {
        daemon_exe.subsystem = .console;
        addWindowsApplicationResources(b, daemon_exe, version, "verde-daemon.exe", "verde-daemon-version.rc");
        addWindowsSystemLibraries(daemon_exe);
    }
    const install_daemon = b.addInstallArtifact(daemon_exe, .{});
    b.getInstallStep().dependOn(&install_daemon.step);

    const gui_exe = b.addExecutable(.{
        .name = "verde-gui",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "build_options", .module = build_options_module },
                .{ .name = "browser_inspector_bundle", .module = inspector_bundle_module },
                .{ .name = "ghostty-vt", .module = ghostty.module("ghostty-vt") },
                .{ .name = "headless", .module = headless_module },
                .{ .name = "verde_remote", .module = remote_module },
                .{ .name = "toml", .module = toml_module },
                .{ .name = "loop_wakeup", .module = loop_wakeup_module },
                .{ .name = "palette", .module = palette_module },
                .{ .name = "platform_paths", .module = platform_paths_module },
                .{ .name = "platform_runtime", .module = platform_runtime_module },
                .{ .name = "platform_windows_known_folders", .module = platform_windows_known_folders_module },
                .{ .name = "zig_dif", .module = zig_dif.module("zig_dif") },
                .{ .name = "zig_markdown", .module = zig_markdown.module("zig_markdown") },
            },
        }),
    });
    gui_exe.build_id = .sha1;
    gui_exe.each_lib_rpath = false;
    if (target.result.os.tag == .macos) {
        gui_exe.headerpad_max_install_names = true;
    }
    const build_fff = if (build_fff_enabled) fff.addFffBuild(b, fff_root, target, fff_cargo_target) else null;
    if (build_fff) |build_step| gui_exe.step.dependOn(&build_step.step);
    if (build_fff) |build_step| daemon_exe.step.dependOn(&build_step.step);
    daemon_exe.root_module.addImport("fff_c", fff_c_module);
    fff.addFffLink(daemon_exe, target.result.os.tag, fff_lib_dir, fff_import_lib);
    switch (target.result.os.tag) {
        .linux => daemon_exe.root_module.addRPathSpecial("$ORIGIN"),
        .macos => {
            daemon_exe.root_module.addRPathSpecial("@executable_path");
            // The key for saved account sign-ins lives in the login keychain
            // (`daemon/connection_key_store.zig`).
            daemon_exe.root_module.linkFramework("Security", .{});
            daemon_exe.root_module.linkFramework("CoreFoundation", .{});
        },
        else => {},
    }
    gui_exe.root_module.link_libc = true;
    useLibcLinker(gui_exe);
    gui_exe.root_module.addIncludePath(b.path("../../vendor"));
    gui_exe.root_module.addImport("fff_c", fff_c_module);
    fff.addFffLink(gui_exe, target.result.os.tag, fff_lib_dir, fff_import_lib);
    gui_exe.root_module.addCSourceFile(.{
        .file = b.path("../../vendor/stb_image_impl.c"),
        .flags = &.{},
    });
    switch (target.result.os.tag) {
        .linux => {
            // Palette speaks the Wayland protocol itself and dlopens Vulkan;
            // only libutil (forkpty) is linked.
            gui_exe.root_module.linkSystemLibrary("util", .{});
        },
        .windows => {
            gui_exe.subsystem = .windows;
            if (target.result.abi == .msvc) {
                // The MSVC GUI subsystem otherwise selects WinMainCRTStartup,
                // while Zig's libc startup exports main for this root module.
                gui_exe.entry = .{ .symbol_name = "mainCRTStartup" };
            }
            addWindowsApplicationResources(b, gui_exe, version, "Verde.exe", "verde-gui-version.rc");
            addWindowsIntegrations(b, gui_exe);
            addWindowsWebView2(b, gui_exe, .{
                .real_webview = browser_backend == .native_webview,
                .include_dir = webview2_include_dir,
                .loader_import_lib = webview2_loader_lib,
            });
            addWindowsSystemLibraries(gui_exe);
        },
        .macos => {
            if (envVar(b, "SDKROOT")) |sdkroot| {
                gui_exe.root_module.addFrameworkPath(.{ .cwd_relative = b.pathJoin(&.{ sdkroot, "System", "Library", "Frameworks" }) });
                gui_exe.root_module.addSystemIncludePath(.{ .cwd_relative = b.pathJoin(&.{ sdkroot, "usr", "include" }) });
            }
            addMacOSSwiftWebView(b, gui_exe, target.result.cpu.arch);
            gui_exe.root_module.linkFramework("AppKit", .{});
            gui_exe.root_module.linkFramework("WebKit", .{});
        },
        else => {},
    }
    switch (target.result.os.tag) {
        .linux => gui_exe.root_module.addRPathSpecial("$ORIGIN"),
        .macos => gui_exe.root_module.addRPathSpecial("@executable_path"),
        else => {},
    }

    // The stable public command is intentionally a separate compilation
    // boundary. It dispatches CLI commands and launches the sibling private
    // GUI without pulling Palette, rendering, or GUI state into its root.
    const cli_exe = b.addExecutable(.{
        .name = "verde",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/cli_main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "build_options", .module = build_options_module },
                .{ .name = "browser_inspector_bundle", .module = inspector_bundle_module },
                .{ .name = "ghostty-vt", .module = ghostty.module("ghostty-vt") },
                .{ .name = "headless", .module = headless_module },
                .{ .name = "verde_remote", .module = remote_module },
                .{ .name = "toml", .module = toml_module },
                .{ .name = "loop_wakeup", .module = loop_wakeup_module },
                .{ .name = "palette", .module = palette_module },
                .{ .name = "platform_paths", .module = platform_paths_module },
                .{ .name = "platform_runtime", .module = platform_runtime_module },
                .{ .name = "platform_windows_known_folders", .module = platform_windows_known_folders_module },
                .{ .name = "zig_dif", .module = zig_dif.module("zig_dif") },
                .{ .name = "zig_markdown", .module = zig_markdown.module("zig_markdown") },
                .{ .name = "zqlite", .module = zqlite.module("zqlite") },
            },
        }),
    });
    cli_exe.build_id = .sha1;
    cli_exe.each_lib_rpath = false;
    cli_exe.root_module.link_libc = true;
    useLibcLinker(cli_exe);
    switch (target.result.os.tag) {
        .linux => cli_exe.root_module.linkSystemLibrary("util", .{}),
        .windows => {
            cli_exe.subsystem = .console;
            addWindowsApplicationResources(b, cli_exe, version, "verde.exe", "verde-cli-version.rc");
            addWindowsIntegrations(b, cli_exe);
            addWindowsSystemLibraries(cli_exe);
        },
        else => {},
    }

    var runtime_integration_module: ?*std.Build.Module = null;
    const integration_mode_options = b.addOptions();
    integration_mode_options.addOption(bool, "enabled", integration_source != null);
    const integration_mode_module = integration_mode_options.createModule();
    gui_exe.root_module.addImport("runtime_integration_mode", integration_mode_module);
    if (integration_source) |source| {
        if (!std.fs.path.isAbsolute(source)) @panic("Runtime integration source must be absolute");
        const integration_options = b.addOptions();
        integration_options.addOption([]const u8, "payload_path", envVar(b, "VERDE_RUNTIME_INTEGRATION_PAYLOAD") orelse "");
        integration_options.addOption([]const u8, "payload_sha256", envVar(b, "VERDE_RUNTIME_INTEGRATION_PAYLOAD_SHA256") orelse "");
        const integration_module = b.createModule(.{ .root_source_file = .{ .cwd_relative = source }, .target = target, .optimize = optimize, .link_libc = true });
        integration_module.addImport("runtime_integration_options", integration_options.createModule());
        // Zig 0.17 has no @cImport: an integration that needs C declarations
        // names one header, translated here and imported as
        // `runtime_integration_c` with the same system libraries' include paths.
        const integration_c = if (envVar(b, "VERDE_RUNTIME_INTEGRATION_C_HEADER")) |header| blk: {
            if (!std.fs.path.isAbsolute(header)) @panic("Runtime integration C header must be absolute");
            break :blk b.addTranslateC(.{ .root_source_file = .{ .cwd_relative = header }, .target = target, .optimize = optimize });
        } else null;
        if (envVar(b, "VERDE_RUNTIME_INTEGRATION_LIBRARIES")) |libraries| {
            var names = std.mem.splitScalar(u8, libraries, ',');
            while (names.next()) |name| {
                if (name.len == 0) @panic("Empty runtime integration library");
                integration_module.linkSystemLibrary(name, .{});
                if (integration_c) |translate| translate.linkSystemLibrary(name, .{});
            }
        }
        if (integration_c) |translate| integration_module.addImport("runtime_integration_c", translate.createModule());
        gui_exe.root_module.addImport("runtime_integration", integration_module);
        runtime_integration_module = integration_module;
    }

    const install_gui = b.addInstallArtifact(gui_exe, .{});
    const install_cli = b.addInstallArtifact(cli_exe, .{});
    const cli_build_step = b.step("cli-build", "Build and install only the public launcher/CLI");
    cli_build_step.dependOn(&install_cli.step);
    // Normal Linux builds give the Rust cdylib a stable SONAME, so the
    // executable's $ORIGIN runpath can resolve the installed sibling library.
    // Keep patchelf only for caller-supplied libraries that may lack one.
    if (target.result.os.tag == .linux and !build_fff_enabled) {
        if (b.findProgram(.{ .names = &.{"patchelf"} })) |patchelf_path| {
            inline for (.{ .{ gui_exe, install_gui }, .{ daemon_exe, install_daemon } }) |entry| {
                const normalize = b.addSystemCommand(&.{ patchelf_path, "--replace-needed", fff_runtime_lib, fff.fffRuntimeName(.linux) });
                normalize.addArtifactArg(entry[0]);
                entry[1].step.dependOn(&normalize.step);
            }
        }
    }
    const dev_build_step = b.step("dev-build", "Build and install the private desktop GUI executable, its browser helper and the fff runtime library");
    dev_build_step.dependOn(&install_gui.step);
    b.getInstallStep().dependOn(&install_gui.step);
    b.getInstallStep().dependOn(&install_cli.step);
    if (target.result.os.tag == .linux and browser_backend == .native_webview) {
        const browser_helper = b.addExecutable(.{
            .name = "verde-browser-linux",
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/browser/platform/linux_helper_main.zig"),
                .target = target,
                .optimize = optimize,
            }),
        });
        browser_helper.build_id = .sha1;
        useLibcLinker(browser_helper);
        addLinuxBrowserHelperSources(b, browser_helper.root_module, false, browser_linux_fdo);
        b.installArtifact(browser_helper);
        // The GUI and helper speak one stdin/stdout protocol; a GUI-only
        // dev-build beside a stale helper sends commands it cannot parse.
        dev_build_step.dependOn(&b.addInstallArtifact(browser_helper, .{}).step);
    }
    const install_fff = b.addInstallBinFile(.{ .cwd_relative = fff_runtime_lib }, fff.fffRuntimeName(target.result.os.tag));
    if (build_fff) |build_step| install_fff.step.dependOn(&build_step.step);
    b.getInstallStep().dependOn(&install_fff.step);
    // verde-gui needs libfff_c beside it ($ORIGIN runpath); without this a
    // dev-build from a clean checkout produces a GUI that cannot start.
    dev_build_step.dependOn(&install_fff.step);
    if (target.result.os.tag == .windows) {
        if (browser_backend == .native_webview) {
            installWindowsRuntime(b, webview2_loader_dll, "WebView2Loader.dll");
        }
    }
    if (target.result.os.tag == .linux) {
        // Zig 0.17 knows install locations only at make time, so the entry's
        // absolute Exec/Icon paths (deployed, i.e. without DESTDIR) are filled
        // in by a make-phase step.
        const desktop_entry = b.addSystemCommand(&.{
            "sh",                  "-c",
            \\printf '%s\n' '[Desktop Entry]' 'Version=1.0' 'Type=Application' 'Name=Verde' \
            \\  'Comment=Desktop chat app for Codex and OpenCode' "Exec=$1/verde" "Icon=$2/verde.png" \
            \\  'Terminal=false' 'Categories=Development;' 'StartupNotify=true' 'StartupWMClass=com.verde.native' > "$3"
            ,
            "verde-desktop-entry",
        });
        const absolute: std.Build.Step.Run.PathArgOptions = .{ .make_absolute = true };
        desktop_entry.addDirectoryArg2(.{ .relative = .{ .base = .deployed_bin } }, absolute);
        desktop_entry.addDirectoryArg2(.{ .relative = .{ .base = .deployed_prefix, .sub_path = "share/pixmaps" } }, absolute);
        const desktop_entry_path = desktop_entry.addOutputFileArg("verde.desktop");
        b.getInstallStep().dependOn(&b.addInstallFileWithDir(
            desktop_entry_path,
            .{ .custom = "share/applications" },
            "verde.desktop",
        ).step);
        b.getInstallStep().dependOn(&b.addInstallFileWithDir(
            b.path("src/assets/verde_logo.png"),
            .{ .custom = "share/pixmaps" },
            "verde.png",
        ).step);
    }

    // Run through the installed public launcher so sibling discovery exercises
    // the same layout used by desktop entries and packaged applications.
    const run_cmd = std.Build.Step.Run.create(b, "run verde");
    run_cmd.addFileArg(.{ .relative = .{
        .base = .install_bin,
        .sub_path = if (target.result.os.tag == .windows) "verde.exe" else "verde",
    } });
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();

    const run_step = b.step("run", "Run the application");
    run_step.dependOn(&run_cmd.step);

    const test_step = b.step("test", "Run unit tests");
    const test_compile_step = b.step("test-compile", "Compile unit tests without running them");
    // Headless package tests are hermetic (std only) and intentionally avoid
    // Palette/Ghostty/zqlite so they stay a fast focused gate for core.* work.
    const headless_tests = b.addTest(.{
        .filters = test_filters,
        .root_module = b.createModule(.{
            .root_source_file = b.path("../headless/src/root.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    const headless_test_step = b.step("headless-test", "Run headless package unit tests (no GUI deps)");
    addTestArtifact(b, headless_test_step, headless_tests, target);
    // The full desktop runner below already includes the headless module. Keep
    // this artifact on its focused step instead of compiling or running the
    // same tests twice in either aggregate step.
    // Remote-runtime infrastructure has its own GUI-free gate so process,
    // transport, profile, and route tests do not depend on the GUI app graph.
    const runtime_tests = b.addTest(.{
        .filters = test_filters,
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/runtime_test_root.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "headless", .module = headless_module },
                .{ .name = "build_options", .module = daemon_build_options_module },
                .{ .name = "verde_remote", .module = remote_module },
                .{ .name = "toml", .module = toml_module },
                .{ .name = "platform_paths", .module = platform_paths_module },
                .{ .name = "platform_runtime", .module = platform_runtime_module },
                .{ .name = "platform_windows_known_folders", .module = platform_windows_known_folders_module },
                .{ .name = "zqlite", .module = zqlite.module("zqlite") },
            },
        }),
    });
    runtime_tests.root_module.link_libc = true;
    useLibcLinker(runtime_tests);
    const integration_test_options = b.addOptions();
    integration_test_options.addOption(bool, "enabled", runtime_integration_module != null);
    runtime_tests.root_module.addImport("runtime_integration_test_options", integration_test_options.createModule());
    if (runtime_integration_module) |module| runtime_tests.root_module.addImport("runtime_integration", module);
    if (build_fff) |build_step| runtime_tests.step.dependOn(&build_step.step);
    runtime_tests.root_module.addImport("fff_c", fff_c_module);
    fff.addFffLink(runtime_tests, target.result.os.tag, fff_lib_dir, fff_import_lib);
    const runtime_test_step = b.step("runtime-test", "Run remote-runtime infrastructure tests (no GUI deps)");
    addTestArtifact(b, runtime_test_step, runtime_tests, target);
    // main.zig registers these modules in the full desktop runner. Running the
    // focused runner here as well duplicated the database-heavy tests, while
    // compiling it here made test-compile rebuild the same graph twice.
    if (target.result.os.tag == .linux and browser_backend == .native_webview) {
        const linux_browser_helper_tests = b.addTest(.{
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/browser/platform/linux_helper_main.zig"),
                .target = target,
                .optimize = optimize,
            }),
        });
        useLibcLinker(linux_browser_helper_tests);
        addLinuxBrowserHelperSources(b, linux_browser_helper_tests.root_module, true, browser_linux_fdo);
        addTestArtifact(b, test_step, linux_browser_helper_tests, target);
        test_compile_step.dependOn(&linux_browser_helper_tests.step);
        // The GUI's Zig mirror of the frame-socket wire structs must match the C header.
        const frame_layout_module = b.createModule(.{
            .root_source_file = b.path("src/browser/platform/layout_test.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        });
        const frame_socket_c = b.addTranslateC(.{
            .root_source_file = b.path("src/browser/platform/frame_socket.h"),
            .target = target,
            .optimize = optimize,
        });
        frame_layout_module.addImport("frame_socket_c", frame_socket_c.createModule());
        const frame_layout_tests = b.addTest(.{ .root_module = frame_layout_module });
        useLibcLinker(frame_layout_tests);
        addTestArtifact(b, test_step, frame_layout_tests, target);
        test_compile_step.dependOn(&frame_layout_tests.step);
    }
    const exe_tests = b.addTest(.{
        .filters = test_filters,
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/desktop_test_root.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "build_options", .module = build_options_module },
                .{ .name = "browser_inspector_bundle", .module = inspector_bundle_module },
                .{ .name = "ghostty-vt", .module = ghostty.module("ghostty-vt") },
                .{ .name = "headless", .module = headless_module },
                .{ .name = "verde_remote", .module = remote_module },
                .{ .name = "render_markdown", .module = render_markdown_module },
                .{ .name = "toml", .module = toml_module },
                .{ .name = "loop_wakeup", .module = loop_wakeup_module },
                .{ .name = "palette", .module = palette.module("palette") },
                .{ .name = "platform_paths", .module = platform_paths_module },
                .{ .name = "platform_runtime", .module = platform_runtime_module },
                .{ .name = "platform_windows_known_folders", .module = platform_windows_known_folders_module },
                .{ .name = "zig_dif", .module = zig_dif.module("zig_dif") },
                .{ .name = "zig_markdown", .module = zig_markdown.module("zig_markdown") },
                .{ .name = "zqlite", .module = zqlite.module("zqlite") },
            },
        }),
    });
    exe_tests.build_id = .sha1;
    // Zig 0.16 resolves `@import("root")` inside a test build to the compiler's
    // test runner, so test-only backend access reaches this root through a
    // self-import instead. Production modules never analyze the branch.
    exe_tests.root_module.addImport("desktop_test_root", exe_tests.root_module);
    exe_tests.root_module.addImport("runtime_integration_mode", integration_mode_module);
    if (runtime_integration_module) |module| exe_tests.root_module.addImport("runtime_integration", module);
    if (build_fff) |build_step| exe_tests.step.dependOn(&build_step.step);
    exe_tests.root_module.addIncludePath(b.path("../../vendor"));
    exe_tests.root_module.addImport("fff_c", fff_c_module);
    fff.addFffLink(exe_tests, target.result.os.tag, fff_lib_dir, fff_import_lib);
    exe_tests.root_module.addCSourceFile(.{
        .file = b.path("../../vendor/stb_image_impl.c"),
        .flags = &.{},
    });
    exe_tests.root_module.link_libc = true;
    useLibcLinker(exe_tests);
    if (target.result.os.tag == .linux) {
        exe_tests.root_module.linkSystemLibrary("util", .{});
    } else if (target.result.os.tag == .macos) {
        if (browser_backend == .native_webview) {
            addMacOSSwiftWebView(b, exe_tests, target.result.cpu.arch);
        } else {
            addMacOSWebViewTestStub(b, exe_tests);
        }
        exe_tests.root_module.linkFramework("AppKit", .{});
        exe_tests.root_module.linkFramework("WebKit", .{});
    } else if (target.result.os.tag == .windows) {
        addWindowsIntegrations(b, exe_tests);
        addWindowsWebView2(b, exe_tests, .{
            .real_webview = browser_backend == .native_webview,
            .include_dir = webview2_include_dir,
            .loader_import_lib = webview2_loader_lib,
        });
        addWindowsSystemLibraries(exe_tests);
    }
    addTestArtifact(b, test_step, exe_tests, target);
    test_compile_step.dependOn(&exe_tests.step);

    // Hermetic headless client ↔ real session-daemon subprocess (tmp pref only).
    // Dedicated binary so the daemon's idle process.exit cannot kill the unit-test runner.
    const headless_daemon_it_exe = b.addExecutable(.{
        .name = "headless-daemon-it",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/headless_daemon_it_main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "build_options", .module = build_options_module },
                .{ .name = "browser_inspector_bundle", .module = inspector_bundle_module },
                .{ .name = "ghostty-vt", .module = ghostty.module("ghostty-vt") },
                .{ .name = "headless", .module = headless_module },
                .{ .name = "verde_remote", .module = remote_module },
                .{ .name = "render_markdown", .module = render_markdown_module },
                .{ .name = "web_gateway_paired_clients", .module = web_gateway_paired_clients_module },
                .{ .name = "toml", .module = toml_module },
                .{ .name = "loop_wakeup", .module = loop_wakeup_module },
                .{ .name = "palette", .module = palette.module("palette") },
                .{ .name = "platform_paths", .module = platform_paths_module },
                .{ .name = "platform_runtime", .module = platform_runtime_module },
                .{ .name = "platform_windows_known_folders", .module = platform_windows_known_folders_module },
                .{ .name = "zig_dif", .module = zig_dif.module("zig_dif") },
                .{ .name = "zig_markdown", .module = zig_markdown.module("zig_markdown") },
                .{ .name = "zqlite", .module = zqlite.module("zqlite") },
            },
        }),
    });
    headless_daemon_it_exe.build_id = .sha1;
    if (build_fff) |build_step| headless_daemon_it_exe.step.dependOn(&build_step.step);
    headless_daemon_it_exe.root_module.addIncludePath(b.path("../../vendor"));
    headless_daemon_it_exe.root_module.addImport("fff_c", fff_c_module);
    fff.addFffLink(headless_daemon_it_exe, target.result.os.tag, fff_lib_dir, fff_import_lib);
    headless_daemon_it_exe.root_module.addCSourceFile(.{
        .file = b.path("../../vendor/stb_image_impl.c"),
        .flags = &.{},
    });
    headless_daemon_it_exe.root_module.link_libc = true;
    useLibcLinker(headless_daemon_it_exe);
    if (target.result.os.tag == .linux) {
        headless_daemon_it_exe.root_module.linkSystemLibrary("util", .{});
    } else if (target.result.os.tag == .macos) {
        if (browser_backend == .native_webview) {
            addMacOSSwiftWebView(b, headless_daemon_it_exe, target.result.cpu.arch);
        } else {
            addMacOSWebViewTestStub(b, headless_daemon_it_exe);
        }
        headless_daemon_it_exe.root_module.linkFramework("AppKit", .{});
        headless_daemon_it_exe.root_module.linkFramework("WebKit", .{});
        // The daemon's key store; see `daemon_exe`.
        headless_daemon_it_exe.root_module.linkFramework("Security", .{});
        headless_daemon_it_exe.root_module.linkFramework("CoreFoundation", .{});
    } else if (target.result.os.tag == .windows) {
        addWindowsIntegrations(b, headless_daemon_it_exe);
        addWindowsWebView2(b, headless_daemon_it_exe, .{
            .real_webview = browser_backend == .native_webview,
            .include_dir = webview2_include_dir,
            .loader_import_lib = webview2_loader_lib,
        });
        addWindowsSystemLibraries(headless_daemon_it_exe);
    }
    const headless_daemon_it_step = b.step("headless-daemon-it", "Hermetic headless client/session-daemon integration test");
    const host = b.graph.host.result;
    const is_native = target.result.os.tag == host.os.tag and
        target.result.cpu.arch == host.cpu.arch and
        target.result.abi == host.abi;
    if (is_native) {
        const run_it = b.addRunArtifact(headless_daemon_it_exe);
        headless_daemon_it_step.dependOn(&run_it.step);
    } else {
        // Foreign targets: compile-only; never spawn Wine/binfmt.
        headless_daemon_it_step.dependOn(&headless_daemon_it_exe.step);
    }

    const fmt_check = b.addFmt(.{ .paths = b.pathList(&.{ "src", "build.zig", "build.zig.zon" }) });
    test_step.dependOn(&fmt_check.step);
    test_compile_step.dependOn(&fmt_check.step);
}

const BrowserBackendKind = enum {
    native_webview,
    stub,
};

const WindowsWebView2Options = struct {
    real_webview: bool,
    include_dir: ?[]const u8 = null,
    loader_import_lib: ?[]const u8 = null,
};

fn addWindowsIntegrations(b: *std.Build, compile: *std.Build.Step.Compile) void {
    if (compile.rootModuleTarget().abi != .msvc) compile.root_module.link_libcpp = true;
    compile.root_module.addCSourceFile(.{
        .file = b.path("src/platform/windows/integrations.cpp"),
        .flags = windowsCppFlags(compile),
    });
}

fn addWindowsWebView2(b: *std.Build, compile: *std.Build.Step.Compile, options: WindowsWebView2Options) void {
    if (options.real_webview) {
        if (compile.rootModuleTarget().abi != .msvc) compile.root_module.link_libcpp = true;
        addMsvcSystemIncludePaths(b, compile);
        if (options.include_dir) |path| compile.root_module.addIncludePath(.{ .cwd_relative = path });
        if (options.loader_import_lib) |path| {
            compile.root_module.addObjectFile(.{ .cwd_relative = path });
        } else {
            compile.root_module.linkSystemLibrary("WebView2Loader", .{});
        }
        compile.root_module.addCSourceFile(.{
            .file = b.path("src/browser/platform/windows_webview2.cpp"),
            .flags = windowsCppFlags(compile),
        });
    } else {
        compile.root_module.addCSourceFile(.{
            .file = b.path("src/browser/platform/windows_webview2_test_stub.c"),
            .flags = &.{},
        });
    }
}

fn windowsCppFlags(compile: *std.Build.Step.Compile) []const []const u8 {
    if (compile.rootModuleTarget().abi == .msvc) {
        // Zig passes -nostdinc++ for MSVC C++ sources even without link_libcpp;
        // Clang otherwise promotes the unused driver argument to an error.
        return &.{ "-std=c++17", "-DUNICODE", "-D_UNICODE", "-Wno-unused-command-line-argument" };
    }
    return &.{ "-std=c++17", "-DUNICODE", "-D_UNICODE" };
}

fn addMsvcSystemIncludePaths(b: *std.Build, compile: *std.Build.Step.Compile) void {
    if (compile.rootModuleTarget().abi != .msvc) return;
    const include_paths = envVar(b, "INCLUDE") orelse return;
    var paths = std.mem.splitScalar(u8, include_paths, ';');
    while (paths.next()) |path| {
        if (!std.ascii.endsWithIgnoreCase(path, "\\winrt") and
            !std.ascii.endsWithIgnoreCase(path, "/winrt")) continue;
        // Zig discovers the core MSVC headers but not the SDK's WinRT path,
        // where WebView2's WRL dependency is installed.
        compile.root_module.addSystemIncludePath(.{ .cwd_relative = path });
    }
}

fn addWindowsSystemLibraries(compile: *std.Build.Step.Compile) void {
    compile.root_module.linkSystemLibrary("advapi32", .{});
    compile.root_module.linkSystemLibrary("ole32", .{});
    compile.root_module.linkSystemLibrary("propsys", .{});
    compile.root_module.linkSystemLibrary("shell32", .{});
    compile.root_module.linkSystemLibrary("shlwapi", .{});
    compile.root_module.linkSystemLibrary("user32", .{});
    compile.root_module.linkSystemLibrary("version", .{});
}

fn addWindowsApplicationResources(
    b: *std.Build,
    compile: *std.Build.Step.Compile,
    version: []const u8,
    original_filename: []const u8,
    resource_name: []const u8,
) void {
    const manifest = addWindowsManifest(b, version);
    manifest.addStepDependencies(&compile.step);
    compile.win32_manifest = manifest;
    compile.root_module.addWin32ResourceFile(.{
        .file = b.path("src/platform/windows/verde.rc"),
        .flags = &.{},
        // Keep the native executable icon beside its resource script so a web
        // favicon change cannot silently replace the Windows application icon.
        .include_paths = &.{b.path("src/platform/windows")},
    });
    compile.root_module.addWin32ResourceFile(.{
        .file = addWindowsVersionResource(b, version, original_filename, resource_name),
        .flags = &.{},
        .include_paths = &.{},
    });
}

fn addWindowsVersionResource(
    b: *std.Build,
    version: []const u8,
    original_filename: []const u8,
    resource_name: []const u8,
) std.Build.LazyPath {
    const numeric = windowsNumericVersion(version);
    const source = b.fmt(
        \\1 VERSIONINFO
        \\FILEVERSION {d},{d},{d},{d}
        \\PRODUCTVERSION {d},{d},{d},{d}
        \\FILEFLAGSMASK 0x3fL
        \\FILEFLAGS 0x0L
        \\FILEOS 0x00040004L
        \\FILETYPE 0x00000001L
        \\FILESUBTYPE 0x00000000L
        \\BEGIN
        \\    BLOCK "StringFileInfo"
        \\    BEGIN
        \\        BLOCK "040904b0"
        \\        BEGIN
        \\            VALUE "CompanyName", "Verde contributors\0"
        \\            VALUE "FileDescription", "Verde native desktop workspace\0"
        \\            VALUE "FileVersion", "{s}\0"
        \\            VALUE "InternalName", "Verde\0"
        \\            VALUE "LegalCopyright", "Copyright (c) Verde contributors\0"
        \\            VALUE "OriginalFilename", "{s}\0"
        \\            VALUE "ProductName", "Verde\0"
        \\            VALUE "ProductVersion", "{s}\0"
        \\        END
        \\    END
        \\    BLOCK "VarFileInfo"
        \\    BEGIN
        \\        VALUE "Translation", 0x0409, 1200
        \\    END
        \\END
        \\
    , .{
        numeric[0], numeric[1],        numeric[2], numeric[3],
        numeric[0], numeric[1],        numeric[2], numeric[3],
        version,    original_filename, version,
    });
    return b.addWriteFiles().add(resource_name, source);
}

fn addWindowsManifest(b: *std.Build, version: []const u8) std.Build.LazyPath {
    const numeric = windowsNumericVersion(version);
    const numeric_text = b.fmt("{d}.{d}.{d}.{d}", .{
        numeric[0], numeric[1], numeric[2], numeric[3],
    });
    const source = std.mem.replaceOwned(
        u8,
        b.allocator,
        @embedFile("src/platform/windows/verde.manifest"),
        "VERDE_NUMERIC_VERSION",
        numeric_text,
    ) catch @panic("OOM");
    defer b.allocator.free(source);
    return b.addWriteFiles().add("verde.manifest", source);
}

fn windowsNumericVersion(version: []const u8) [4]u16 {
    const zero = @as([4]u16, @splat(0));
    const numeric_version = if (version.len > 1 and
        (version[0] == 'v' or version[0] == 'V') and
        version[1] >= '0' and version[1] <= '9')
        version[1..]
    else
        version;
    const core_end = std.mem.findAny(u8, numeric_version, "-+") orelse numeric_version.len;
    const core = numeric_version[0..core_end];
    if (core.len == 0) return zero;

    for (core) |character| {
        if ((character < '0' or character > '9') and character != '.') return zero;
    }

    var result = zero;
    var index: usize = 0;
    var parts = std.mem.splitScalar(u8, core, '.');
    while (parts.next()) |part| {
        if (part.len == 0) return zero;
        if (index == result.len) {
            @panic("numeric version core may contain at most four components");
        }
        result[index] = std.fmt.parseUnsigned(u16, part, 10) catch
            @panic("numeric version components must fit in an unsigned 16-bit integer");
        index += 1;
    }
    return result;
}

fn isValidVersion(version: []const u8) bool {
    if (version.len == 0 or !isAsciiAlphaNumeric(version[0])) return false;
    for (version[1..]) |character| {
        if (!isAsciiAlphaNumeric(character) and
            character != '.' and character != '_' and character != '+' and character != '-')
        {
            return false;
        }
    }
    return true;
}

fn isAsciiAlphaNumeric(character: u8) bool {
    return (character >= '0' and character <= '9') or
        (character >= 'A' and character <= 'Z') or
        (character >= 'a' and character <= 'z');
}

test "Windows numeric version keeps the release core and drops prerelease metadata" {
    try std.testing.expectEqual([_]u16{ 0, 1, 27, 0 }, windowsNumericVersion("0.1.27-internal-20260710"));
    try std.testing.expectEqual([_]u16{ 0, 1, 27, 0 }, windowsNumericVersion("v0.1.27"));
    try std.testing.expectEqual([_]u16{ 1, 2, 3, 4 }, windowsNumericVersion("1.2.3.4+build.9"));
}

test "build version accepts only resource-safe ASCII" {
    try std.testing.expect(isValidVersion("0.1.27-internal-20260710"));
    try std.testing.expect(!isValidVersion("0.1.27 internal"));
    try std.testing.expect(!isValidVersion("-preview"));
}

/// `-Dtest-filter=<substring>` (repeatable) compiles only matching tests, so a
/// focused edit skips analysis and codegen for the rest of the suite.
pub fn testFilters(b: *std.Build) []const []const u8 {
    return b.option([]const []const u8, "test-filter", "Compile and run only tests whose name contains this substring (repeatable)") orelse &.{};
}

/// Libc-linked artifacts build with LLVM and link with LLD: Zig 0.16's
/// self-hosted ELF linker cannot consume the system crt1.o (.sframe
/// relocations), and the self-hosted x86 backend miscompiles Verde. Mach-O
/// has no LLD and keeps Zig's own linker.
/// The WPE WebKit browser helper: the WPE Platform API display (default) plus,
/// with `-Dbrowser-linux-fdo=true`, the legacy wpebackend-fdo + EGL/GLES
/// backend selected with VERDE_BROWSER_LINUX_BACKEND=fdo. JavaScriptCore comes
/// from WPE WebKit itself (`wpe-webkit-2.0/jsc`, exported by libWPEWebKit), so
/// no separate javascriptcoregtk (WebKitGTK) package is needed.
fn addLinuxBrowserHelperSources(b: *std.Build, module: *std.Build.Module, testing: bool, fdo: bool) void {
    module.link_libc = true;
    const fdo_flag = if (fdo) "-DVERDE_BROWSER_LINUX_WITH_FDO=1" else "-DVERDE_BROWSER_LINUX_WITH_FDO=0";
    module.addCSourceFiles(.{
        .root = b.path("src/browser/platform"),
        .files = &.{ "linux_wpe.c", "linux_wpe_platform.c", "frame_socket.c" },
        .flags = if (testing) &.{ "-std=gnu11", fdo_flag, "-DVERDE_BROWSER_LINUX_TESTING=1" } else &.{ "-std=gnu11", fdo_flag },
    });
    module.addIncludePath(b.path("src/browser/platform"));
    inline for (.{ "wpe-webkit-2.0", "wpe-platform-2.0" }) |lib| {
        module.linkSystemLibrary(lib, .{ .use_pkg_config = .force });
    }
    if (fdo) inline for (.{ "wpebackend-fdo-1.0", "egl", "glesv2" }) |lib| {
        module.linkSystemLibrary(lib, .{ .use_pkg_config = .force });
    };
}

fn useLibcLinker(compile: *std.Build.Step.Compile) void {
    compile.use_llvm = true;
    compile.use_lld = compile.rootModuleTarget().ofmt != .macho;
}

fn addTestArtifact(
    b: *std.Build,
    test_step: *std.Build.Step,
    artifact: *std.Build.Step.Compile,
    target: std.Build.ResolvedTarget,
) void {
    const host = b.graph.host.result;
    // Keep a real linked artifact in the cache. Without an emitted-bin
    // consumer Zig can reduce a compile-only test to `-fno-emit-bin`.
    _ = artifact.getEmittedBin();
    const is_native = target.result.os.tag == host.os.tag and
        target.result.cpu.arch == host.cpu.arch and
        target.result.abi == host.abi;
    if (is_native) {
        test_step.dependOn(&b.addRunArtifact(artifact).step);
    } else {
        // Foreign test binaries are compile checks only; never invoke Wine/binfmt implicitly.
        test_step.dependOn(&artifact.step);
    }
}

fn installWindowsRuntime(b: *std.Build, source_path: ?[]const u8, name: []const u8) void {
    const path = source_path orelse return;
    b.getInstallStep().dependOn(&b.addInstallFileWithDir(
        .{ .cwd_relative = path },
        .bin,
        name,
    ).step);
}

fn addMacOSSwiftWebView(b: *std.Build, compile: *std.Build.Step.Compile, arch: std.Target.Cpu.Arch) void {
    const swift_target = switch (arch) {
        .aarch64 => "arm64-apple-macosx13.0",
        .x86_64 => "x86_64-apple-macosx13.0",
        else => @panic("unsupported macOS Swift architecture"),
    };
    const swift_obj = b.addSystemCommand(&.{
        "xcrun",
        "swiftc",
        "-parse-as-library",
        "-emit-object",
        "-O",
        "-sdk",
        macOSSDKRoot(b),
        "-target",
        swift_target,
        "-module-name",
        "VerdeMacWebView",
    });
    swift_obj.addFileArg(b.path("src/browser/platform/macos_wkwebview.swift"));
    swift_obj.addArg("-o");
    const object_path = swift_obj.addOutputFileArg(b.fmt("macos_wkwebview-{s}.o", .{@tagName(arch)}));
    compile.root_module.addObjectFile(object_path);
    compile.root_module.addLibraryPath(.{ .cwd_relative = b.pathJoin(&.{ macOSSDKRoot(b), "usr", "lib", "swift" }) });
    compile.root_module.addLibraryPath(.{ .cwd_relative = "/Library/Developer/CommandLineTools/usr/lib/swift/macosx" });
    compile.root_module.addRPath(.{ .cwd_relative = "/Library/Developer/CommandLineTools/usr/lib/swift/macosx" });
    compile.root_module.linkSystemLibrary("swiftCore", .{});
    compile.root_module.linkSystemLibrary("swiftFoundation", .{});
    compile.root_module.linkSystemLibrary("swiftDispatch", .{});
    compile.root_module.linkSystemLibrary("swiftCoreFoundation", .{});
    compile.root_module.linkSystemLibrary("swiftCoreGraphics", .{});
    compile.root_module.linkSystemLibrary("swiftCoreImage", .{});
    compile.root_module.linkSystemLibrary("swiftDarwin", .{});
    compile.root_module.linkSystemLibrary("swiftIOKit", .{});
    compile.root_module.linkSystemLibrary("swiftMetal", .{});
    compile.root_module.linkSystemLibrary("swiftOSLog", .{});
    compile.root_module.linkSystemLibrary("swiftObjectiveC", .{});
    compile.root_module.linkSystemLibrary("swiftQuartzCore", .{});
    compile.root_module.linkSystemLibrary("swiftUniformTypeIdentifiers", .{});
    compile.root_module.linkSystemLibrary("swiftWebKit", .{});
    compile.root_module.linkSystemLibrary("swiftXPC", .{});
    compile.root_module.linkSystemLibrary("swiftos", .{});
    compile.step.dependOn(&swift_obj.step);
}

fn addMacOSWebViewTestStub(b: *std.Build, compile: *std.Build.Step.Compile) void {
    compile.root_module.addCSourceFile(.{
        .file = b.path("src/browser/platform/macos_wkwebview_test_stub.c"),
        .flags = &.{},
    });
}

fn macOSSDKRoot(b: *std.Build) []const u8 {
    if (envVar(b, "SDKROOT")) |sdkroot| return sdkroot;
    const candidates = [_][]const u8{
        "/Library/Developer/CommandLineTools/SDKs/MacOSX14.5.sdk",
        "/Library/Developer/CommandLineTools/SDKs/MacOSX14.sdk",
        "/Library/Developer/CommandLineTools/SDKs/MacOSX.sdk",
    };
    for (candidates) |sdkroot| {
        std.Io.Dir.accessAbsolute(b.graph.io, b.pathJoin(&.{ sdkroot, "usr", "lib", "swift", "libswiftCore.tbd" }), .{}) catch continue;
        return sdkroot;
    }
    return "/Library/Developer/CommandLineTools/SDKs/MacOSX.sdk";
}

/// Zig 0.17 caches the build configuration without hashing the environment,
/// so a cached configuration would keep stale values. Reading the environment
/// therefore opts this build out of that cache, matching Zig 0.16 where
/// `build()` always ran.
fn envVar(b: *std.Build, name: []const u8) ?[]const u8 {
    b.graph.poisonCache();
    return b.graph.environ_map.get(name);
}
