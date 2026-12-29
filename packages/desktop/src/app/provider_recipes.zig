//! Verified installation and sign-in recipes for every AI provider and platform.
//!
//! Each entry captures the official upstream discovery endpoint, archive/binary
//! layout, checksum algorithm, and sign-in route so installations leave behind
//! the exact files each provider's own updater expects.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const db_types = @import("../db/types.zig");
const platform_paths = @import("platform_paths");

pub const Provider = db_types.Provider;

pub const Platform = enum {
    macos_arm64,
    macos_x64,
    linux_x64,
    linux_arm64,
    windows_x64,
    linux_x64_musl,
    linux_arm64_musl,
    windows_arm64,

    pub fn isWindows(self: Platform) bool {
        return self == .windows_x64 or self == .windows_arm64;
    }

    pub fn isMacos(self: Platform) bool {
        return self == .macos_arm64 or self == .macos_x64;
    }

    pub fn isLinux(self: Platform) bool {
        return switch (self) {
            .linux_x64, .linux_arm64, .linux_x64_musl, .linux_arm64_musl => true,
            else => false,
        };
    }

    pub fn isMusl(self: Platform) bool {
        return self == .linux_x64_musl or self == .linux_arm64_musl;
    }

    /// Detects the running host platform, including Rosetta 2 on macOS
    /// (preferring native arm64 builds on Apple Silicon) and musl libc on Linux.
    pub fn current() ?Platform {
        return switch (builtin.os.tag) {
            .macos => switch (builtin.cpu.arch) {
                .aarch64 => .macos_arm64,
                .x86_64 => if (detectMacosRosetta()) .macos_arm64 else .macos_x64,
                else => null,
            },
            .linux => switch (builtin.cpu.arch) {
                .x86_64 => if (detectLinuxMusl()) .linux_x64_musl else .linux_x64,
                .aarch64 => if (detectLinuxMusl()) .linux_arm64_musl else .linux_arm64,
                else => null,
            },
            .windows => switch (builtin.cpu.arch) {
                .x86_64 => .windows_x64,
                .aarch64 => .windows_arm64,
                else => null,
            },
            else => null,
        };
    }
};

pub const PRIMARY_PLATFORMS = [_]Platform{
    .macos_arm64,
    .macos_x64,
    .linux_x64,
    .linux_arm64,
    .windows_x64,
};

const macos_sysctl = if (builtin.os.tag == .macos) struct {
    extern "c" fn sysctlbyname(
        name: [*:0]const u8,
        oldp: ?*anyopaque,
        oldlenp: *usize,
        newp: ?*const anyopaque,
        newlen: usize,
    ) c_int;

    fn readInt(name: [*:0]const u8) ?c_int {
        var val: c_int = 0;
        var len: usize = @sizeOf(c_int);
        if (sysctlbyname(name, &val, &len, null, 0) != 0 or len < @sizeOf(c_int)) return null;
        return val;
    }
} else struct {};

fn detectMacosRosetta() bool {
    if (builtin.os.tag != .macos) return false;
    return (macos_sysctl.readInt("sysctl.proc_translated") orelse 0) == 1;
}

/// Returns false on Intel Macs that lack AVX2 (so OpenCode can select its
/// `darwin-x64-baseline` package, matching `opencode.ai/v2/install`).
pub fn macosHasAvx2() bool {
    if (builtin.os.tag != .macos or builtin.cpu.arch != .x86_64) return true;
    return (macos_sysctl.readInt("hw.optional.avx2_0") orelse 1) != 0;
}

fn detectLinuxMusl() bool {
    if (builtin.os.tag != .linux) return false;
    const markers = [_][*:0]const u8{
        "/lib/libc.musl-x86_64.so.1",
        "/lib/libc.musl-aarch64.so.1",
        "/etc/alpine-release",
    };
    for (markers) |marker| {
        if (std.c.access(marker, std.c.F_OK) == 0) return true;
    }
    return false;
}

pub const ArchiveKind = enum {
    raw_binary,
    gzip_binary,
    tar_gz,
    zip,
};

pub const Checksum = union(enum) {
    sha256: [32]u8,
    sha512: [64]u8,
};

/// Pinned Node.js LTS release used privately by Verde's Claude helper
/// (and any provider needing a modern Node runtime without touching the user's PATH).
pub const NODE_VERSION = "26.15.1";
pub const NODE_DIR_NAME = "node-v" ++ NODE_VERSION;

pub const NodeArtifact = struct {
    url: []const u8,
    archive_kind: ArchiveKind,
    sha256: [32]u8,
};

/// Pinned Node.js v26.15.1 download URLs and SHA-256 digests from
/// `https://nodejs.org/dist/v26.15.1/SHASUMS256.txt`.
pub fn pinnedNodeArtifact(platform: Platform) ?NodeArtifact {
    return switch (platform) {
        .macos_arm64 => .{
            .url = "https://nodejs.org/dist/v26.15.1/node-v26.15.1-darwin-arm64.tar.gz",
            .archive_kind = .tar_gz,
            .sha256 = comptimeHex32("61736b6519adcc3142aba5a7cffe0763cd750f96b58a27ea4c95f109d9fe6515"),
        },
        .macos_x64 => .{
            .url = "https://nodejs.org/dist/v26.15.1/node-v26.15.1-darwin-x64.tar.gz",
            .archive_kind = .tar_gz,
            .sha256 = comptimeHex32("e03baed9ebdf74d98987bff133984d3546458ace517fe6669c6e995ff0c61a32"),
        },
        .linux_x64 => .{
            .url = "https://nodejs.org/dist/v26.15.1/node-v26.15.1-linux-x64.tar.gz",
            .archive_kind = .tar_gz,
            .sha256 = comptimeHex32("1866b4e5a0116e006cdffd40c32980429760613406df18fa5e8900efd0a662cd"),
        },
        .linux_arm64 => .{
            .url = "https://nodejs.org/dist/v26.15.1/node-v26.15.1-linux-arm64.tar.gz",
            .archive_kind = .tar_gz,
            .sha256 = comptimeHex32("445cbe20f8dd106dabd470c81bcb0f7758684dac81dc2b68dffcb8af6de927b5"),
        },
        .linux_x64_musl => .{
            .url = "https://nodejs.org/dist/v26.15.1/node-v26.15.1-linux-x64-musl.tar.gz",
            .archive_kind = .tar_gz,
            .sha256 = comptimeHex32("c73d3bc92ade871b5d7a1f325deb7ea411503b3b7094b71833f7562a5b7bf0dd"),
        },
        .windows_x64 => .{
            .url = "https://nodejs.org/dist/v26.15.1/node-v26.15.1-win-x64.zip",
            .archive_kind = .zip,
            .sha256 = comptimeHex32("d2547f11d5f9b9d227c73ae32ce7c47ea9acfdf1fe77421268909c5e0c37de1e"),
        },
        .windows_arm64 => .{
            .url = "https://nodejs.org/dist/v26.15.1/node-v26.15.1-win-arm64.zip",
            .archive_kind = .zip,
            .sha256 = comptimeHex32("41319cc1ed09ff2ec785fcc23343867d03e9479c5ebed3546a7fa50fb220729a"),
        },
        .linux_arm64_musl => null,
    };
}

/// Directory holding Verde's private Node.js installation:
/// `<Verde data dir>/tools/node-v26.15.1`.
pub fn privateNodeDirAlloc(allocator: Allocator) ![]u8 {
    const data_dir = try platform_paths.localDataDir(allocator, "verde", "Native");
    defer allocator.free(data_dir);
    return std.fs.path.join(allocator, &.{ data_dir, "tools", NODE_DIR_NAME });
}

/// Directory containing the private `node` executable (`bin/` on POSIX, root on Windows).
pub fn privateNodeBinDirAlloc(allocator: Allocator) ![]u8 {
    const node_dir = try privateNodeDirAlloc(allocator);
    if (builtin.os.tag == .windows) return node_dir;
    defer allocator.free(node_dir);
    return std.fs.path.join(allocator, &.{ node_dir, "bin" });
}

/// Marker file recording that the user explicitly chose OpenCode's keyless
/// free start (`opencode/deepseek-v4.1-flash-free`, not used for training).
pub fn opencodeFreeMarkerPathAlloc(allocator: Allocator) ![]u8 {
    const data_dir = try platform_paths.localDataDir(allocator, "verde", "Native");
    defer allocator.free(data_dir);
    return std.fs.path.join(allocator, &.{ data_dir, "opencode-free-accepted" });
}

/// Default OpenCode free model when the user selects "Start free, no account".
/// Chosen because OpenCode's privacy policy states it is not used for training
/// (unlike Big Pickle).
pub const OPENCODE_FREE_MODEL = "opencode/deepseek-v4.1-flash-free";

/// How the engine resolves the latest download URL and verified checksum.
pub const InstallSource = union(enum) {
    /// `downloads.claude.ai/claude-code-releases/latest` -> `<V>/manifest.json` (sha256)
    /// -> `<V>/<platform_key>/claude[.exe]`, then runs `<binary> install`.
    claude_manifest: struct {
        base_url: []const u8 = "https://downloads.claude.ai/claude-code-releases",
        platform_key: []const u8,
        binary_name: []const u8,
    },
    /// `releases.openai.com/codex/channels/latest` (fallback GitHub) ->
    /// `codex-package_SHA256SUMS` + `codex-package-<triple>.tar.gz`.
    codex_release: struct {
        channel_url: []const u8 = "https://releases.openai.com/codex/channels/latest",
        github_latest_url: []const u8 = "https://api.github.com/repos/openai/codex/releases/latest",
        releases_base_url: []const u8 = "https://releases.openai.com/codex/releases",
        github_download_base: []const u8 = "https://github.com/openai/codex/releases/download",
        triple: []const u8,
        package_asset: []const u8,
        sums_asset: []const u8 = "codex-package_SHA256SUMS",
    },
    /// Scrapes version from `cursor.com/install`, downloads
    /// `downloads.cursor.com/lab/<V>/<os>/<arch>/<package>` + `.sha256` with no redirects.
    cursor_lab: struct {
        version_script_url: []const u8 = "https://cursor.com/install",
        download_base_url: []const u8 = "https://downloads.cursor.com/lab",
        os_segment: []const u8,
        arch_segment: []const u8,
        package_name: []const u8,
        archive_kind: ArchiveKind,
    },
    /// `opencode.ai/update/api/latest/cli/npm` -> npm registry metadata ->
    /// `.dist.tarball` + `.dist.integrity` (sha512 SRI). Direct unpack, no `npm`.
    opencode_npm: struct {
        latest_api_url: []const u8 = "https://opencode.ai/update/api/latest/cli/npm",
        registry_url: []const u8 = "https://registry.npmjs.org",
        target_suffix: []const u8,
        binary_name: []const u8,
    },
    /// GitHub releases of `earendil-works/pi` + `SHA256SUMS`.
    pi_github: struct {
        release_api_url: []const u8 = "https://api.github.com/repos/earendil-works/pi/releases/latest",
        asset_name: []const u8,
        archive_kind: ArchiveKind,
        binary_name: []const u8,
    },
    /// `releases.fx.sh/latest.txt` -> `<V>/fx-<platform>.tar.gz` + `.sha256`.
    fx_release: struct {
        base_url: []const u8 = "https://releases.fx.sh",
        platform_slug: []const u8,
    },
    /// `x.ai/cli/unified/latest[-windows]` (fallback GCS) ->
    /// `agent-host-<V>-<platform>[.exe]` (`.gz` preferred, then plain) + `.sha256`.
    grok_unified: struct {
        primary_base_url: []const u8 = "https://x.ai/cli/unified",
        fallback_base_url: []const u8 = "https://storage.googleapis.com/grok-build-public-artifacts/cli/unified",
        pointer_name: []const u8,
        platform_slug: []const u8,
        exe_suffix: []const u8,
    },
    /// `api.meta.ai/muse-code/channels/muse-stable` -> `manifest_url` ->
    /// `artifacts.<platform>.{url,checksum,size}` + `muse-launcher.{sh,ps1}`.
    muse_channel: struct {
        channel_url: []const u8 = "https://api.meta.ai/muse-code/channels/muse-stable",
        launcher_url: []const u8,
        platform_key: []const u8,
        is_windows: bool,
    },
    /// `antigravity-cli-auto-updater-.../manifests/<platform>.json` -> `url` + `sha512`.
    antigravity_manifest: struct {
        manifest_url: []const u8,
        is_windows: bool,
    },
    unsupported: []const u8,
};

pub const AccountChoice = struct {
    id: []const u8,
    label: []const u8,
};

pub const SignInKind = enum {
    /// Codex: prefer `codex app-server` `account/login/start` JSON-RPC, fallback to PTY `codex login`.
    codex_rpc,
    /// Run provider's login command in a hidden PTY, capture URL/code, open browser.
    pty_login,
    /// Present `choices` first (e.g. Pi account provider), then run PTY login for that choice.
    choice_then_pty,
    /// Provider has no sign-in flow managed by this engine.
    none,
};

pub const SignInTransport = enum {
    /// Plain stdin/stdout/stderr pipes (preferred where supported; also keeps
    /// CLIs like Muse from auto-opening a browser so Verde opens the page).
    pipe,
    /// Hidden pseudo-terminal (required by CLIs like Pi whose interactive auth
    /// flow refuses plain pipes).
    pty,
};

pub const SignInSpec = struct {
    kind: SignInKind,
    transport: SignInTransport = .pipe,
    /// Login argv when `kind` is `.pty_login` (or fallback for `.codex_rpc`).
    login_argv: []const []const u8 = &.{},
    /// Account choices offered during `.choosing` when `kind == .choice_then_pty`.
    choices: []const AccountChoice = &.{},
    /// Status check command run before and after sign-in, if available.
    status_argv: []const []const u8 = &.{},
    /// Whether this provider may prompt for an authorization code pasted back from the browser.
    may_need_pasted_code: bool = false,
};

pub const Recipe = struct {
    provider: Provider,
    platform: Platform,
    executable: []const u8,
    /// Alternate executable name accepted as already installed (e.g. Cursor's `agent`).
    alt_executable: ?[]const u8 = null,
    /// Minimum Node.js major version needed by Verde's helper for this provider.
    needs_node_min_major: ?u32 = null,
    source: InstallSource,
    sign_in: SignInSpec,

    pub fn isSupported(self: Recipe) bool {
        return self.source != .unsupported;
    }

    pub fn unsupportedReason(self: Recipe) ?[]const u8 {
        return switch (self.source) {
            .unsupported => |reason| reason,
            else => null,
        };
    }
};

/// Account choices presented for Pi (`pi auth login <id>`).
pub const PI_ACCOUNT_CHOICES = [_]AccountChoice{
    .{ .id = "anthropic", .label = "Claude (Anthropic)" },
    .{ .id = "openai-codex", .label = "ChatGPT (OpenAI Codex)" },
    .{ .id = "google-gemini-cli", .label = "Gemini (Google)" },
    .{ .id = "github-copilot", .label = "GitHub Copilot" },
};

/// Account choices presented for OpenCode. Starts with the keyless free tier
/// (using `OPENCODE_FREE_MODEL`), followed by OpenCode's device-auth account
/// and ChatGPT browser OAuth.
pub const OPENCODE_ACCOUNT_CHOICES = [_]AccountChoice{
    .{ .id = "free", .label = "Start free, no account" },
    .{ .id = "opencode", .label = "OpenCode account" },
    .{ .id = "openai", .label = "ChatGPT" },
};

/// Returns the non-interactive `--method` argv for an OpenCode account choice,
/// or `null` for `"free"` (no sign-in needed).
pub fn opencodeLoginArgv(choice_id: []const u8) ?[]const []const u8 {
    if (std.mem.eql(u8, choice_id, "free")) return null;
    if (std.mem.eql(u8, choice_id, "opencode")) {
        return &.{ "opencode", "auth", "login", "--standalone", "opencode", "--method", "device" };
    }
    if (std.mem.eql(u8, choice_id, "openai")) {
        return &.{ "opencode", "auth", "login", "--standalone", "openai", "--method", "chatgpt-browser" };
    }
    return null;
}

/// Account choices presented for FX (`fx login <id>`).
pub const FX_ACCOUNT_CHOICES = [_]AccountChoice{
    .{ .id = "vercel", .label = "Vercel AI Gateway" },
    .{ .id = "google", .label = "Google (AI Ultra)" },
    .{ .id = "codex", .label = "ChatGPT (Codex)" },
    .{ .id = "grok", .label = "Grok" },
};

/// Looks up the exact installation and sign-in recipe for `(provider, platform)`.
pub fn lookup(provider: Provider, platform: Platform) Recipe {
    return switch (provider) {
        .claude => claudeRecipe(platform),
        .codex => codexRecipe(platform),
        .cursor => cursorRecipe(platform),
        .opencode => opencodeRecipe(platform),
        .pi => piRecipe(platform),
        .fx => fxRecipe(platform),
        .grok => grokRecipe(platform),
        .muse => museRecipe(platform),
        .antigravity => antigravityRecipe(platform),
        .custom_acp => .{
            .provider = .custom_acp,
            .platform = platform,
            .executable = "",
            .source = .{ .unsupported = "Custom agents are set up in Settings." },
            .sign_in = .{ .kind = .none },
        },
    };
}

fn claudeRecipe(platform: Platform) Recipe {
    const key: []const u8 = switch (platform) {
        .macos_arm64 => "darwin-arm64",
        .macos_x64 => "darwin-x64",
        .linux_x64 => "linux-x64",
        .linux_arm64 => "linux-arm64",
        .linux_x64_musl => "linux-x64-musl",
        .linux_arm64_musl => "linux-arm64-musl",
        .windows_x64 => "win32-x64",
        .windows_arm64 => "win32-arm64",
    };
    return .{
        .provider = .claude,
        .platform = platform,
        .executable = if (platform.isWindows()) "claude.exe" else "claude",
        .needs_node_min_major = 18,
        .source = .{ .claude_manifest = .{
            .platform_key = key,
            .binary_name = if (platform.isWindows()) "claude.exe" else "claude",
        } },
        .sign_in = .{
            .kind = .pty_login,
            .login_argv = &.{ "claude", "auth", "login" },
            .status_argv = &.{ "claude", "auth", "status" },
            .may_need_pasted_code = true,
        },
    };
}

fn codexRecipe(platform: Platform) Recipe {
    const triple: []const u8 = switch (platform) {
        .macos_arm64 => "aarch64-apple-darwin",
        .macos_x64 => "x86_64-apple-darwin",
        .linux_x64, .linux_x64_musl => "x86_64-unknown-linux-musl",
        .linux_arm64, .linux_arm64_musl => "aarch64-unknown-linux-musl",
        .windows_x64 => "x86_64-pc-windows-msvc",
        .windows_arm64 => "aarch64-pc-windows-msvc",
    };
    const package_asset: []const u8 = switch (platform) {
        .macos_arm64 => "codex-package-aarch64-apple-darwin.tar.gz",
        .macos_x64 => "codex-package-x86_64-apple-darwin.tar.gz",
        .linux_x64, .linux_x64_musl => "codex-package-x86_64-unknown-linux-musl.tar.gz",
        .linux_arm64, .linux_arm64_musl => "codex-package-aarch64-unknown-linux-musl.tar.gz",
        .windows_x64 => "codex-package-x86_64-pc-windows-msvc.tar.gz",
        .windows_arm64 => "codex-package-aarch64-pc-windows-msvc.tar.gz",
    };
    return .{
        .provider = .codex,
        .platform = platform,
        .executable = if (platform.isWindows()) "codex.exe" else "codex",
        .source = .{ .codex_release = .{
            .triple = triple,
            .package_asset = package_asset,
        } },
        .sign_in = .{
            .kind = .codex_rpc,
            .login_argv = &.{ "codex", "login" },
            .status_argv = &.{ "codex", "login", "status" },
        },
    };
}

fn cursorRecipe(platform: Platform) Recipe {
    const os_seg: []const u8 = if (platform.isMacos()) "darwin" else if (platform.isWindows()) "windows" else "linux";
    const arch_seg: []const u8 = switch (platform) {
        .macos_arm64, .linux_arm64, .linux_arm64_musl, .windows_arm64 => "arm64",
        .macos_x64, .linux_x64, .linux_x64_musl, .windows_x64 => "x64",
    };
    const is_win = platform.isWindows();
    return .{
        .provider = .cursor,
        .platform = platform,
        .executable = if (is_win) "cursor-agent.cmd" else "cursor-agent",
        .alt_executable = if (is_win) "cursor-agent.exe" else null,
        .source = .{ .cursor_lab = .{
            .os_segment = os_seg,
            .arch_segment = arch_seg,
            .package_name = if (is_win) "agent-cli-package.zip" else "agent-cli-package.tar.gz",
            .archive_kind = if (is_win) .zip else .tar_gz,
        } },
        .sign_in = .{
            .kind = .pty_login,
            .transport = .pipe,
            .login_argv = &.{ "cursor-agent", "login" },
            .status_argv = &.{ "cursor-agent", "status", "--format", "json" },
        },
    };
}

fn opencodeRecipe(platform: Platform) Recipe {
    const target_suffix: []const u8 = switch (platform) {
        .macos_arm64 => "darwin-arm64",
        .macos_x64 => "darwin-x64",
        .linux_x64 => "linux-x64",
        .linux_arm64 => "linux-arm64",
        .linux_x64_musl => "linux-x64-musl",
        .linux_arm64_musl => "linux-arm64-musl",
        .windows_x64 => "windows-x64",
        .windows_arm64 => "windows-arm64",
    };
    return .{
        .provider = .opencode,
        .platform = platform,
        .executable = if (platform.isWindows()) "opencode.exe" else "opencode",
        .source = .{ .opencode_npm = .{
            .target_suffix = target_suffix,
            .binary_name = if (platform.isWindows()) "opencode.exe" else "opencode",
        } },
        .sign_in = .{
            .kind = .choice_then_pty,
            .transport = .pipe,
            .login_argv = &.{ "opencode", "auth", "login", "--standalone" },
            .choices = &OPENCODE_ACCOUNT_CHOICES,
            .status_argv = &.{ "opencode", "auth", "list", "--standalone", "--format", "json" },
            .may_need_pasted_code = false,
        },
    };
}

fn piRecipe(platform: Platform) Recipe {
    const asset_name: []const u8 = switch (platform) {
        .macos_arm64 => "pi-darwin-arm64.tar.gz",
        .macos_x64 => "pi-darwin-x64.tar.gz",
        .linux_x64, .linux_x64_musl => "pi-linux-x64.tar.gz",
        .linux_arm64, .linux_arm64_musl => "pi-linux-arm64.tar.gz",
        .windows_x64 => "pi-windows-x64.zip",
        .windows_arm64 => "pi-windows-arm64.zip",
    };
    const is_win = platform.isWindows();
    return .{
        .provider = .pi,
        .platform = platform,
        .executable = if (is_win) "pi.cmd" else "pi",
        .alt_executable = if (is_win) "pi.exe" else null,
        .source = .{ .pi_github = .{
            .asset_name = asset_name,
            .archive_kind = if (is_win) .zip else .tar_gz,
            .binary_name = if (is_win) "pi.exe" else "pi",
        } },
        .sign_in = .{
            .kind = .choice_then_pty,
            .transport = .pty,
            .login_argv = &.{ "pi", "auth", "login" },
            .choices = &PI_ACCOUNT_CHOICES,
            .status_argv = &.{ "pi", "auth", "check" },
            .may_need_pasted_code = true,
        },
    };
}

fn fxRecipe(platform: Platform) Recipe {
    if (platform.isWindows()) {
        return .{
            .provider = .fx,
            .platform = platform,
            .executable = "fx",
            .source = .{ .unsupported = "FX is not available on Windows yet." },
            .sign_in = .{ .kind = .none },
        };
    }
    const slug: []const u8 = switch (platform) {
        .macos_arm64 => "macos-aarch64",
        .macos_x64 => "macos-x86_64",
        .linux_x64, .linux_x64_musl => "linux-x86_64",
        .linux_arm64, .linux_arm64_musl => "linux-aarch64",
        .windows_x64, .windows_arm64 => unreachable,
    };
    return .{
        .provider = .fx,
        .platform = platform,
        .executable = "fx",
        .source = .{ .fx_release = .{ .platform_slug = slug } },
        .sign_in = .{
            .kind = .choice_then_pty,
            .login_argv = &.{ "fx", "login" },
            .choices = &FX_ACCOUNT_CHOICES,
            .status_argv = &.{ "fx", "status", "--json" },
        },
    };
}

fn grokRecipe(platform: Platform) Recipe {
    const slug: []const u8 = switch (platform) {
        .macos_arm64 => "macos-aarch64",
        .macos_x64 => "macos-x86_64",
        .linux_x64, .linux_x64_musl => "linux-x86_64",
        .linux_arm64, .linux_arm64_musl => "linux-aarch64",
        .windows_x64 => "windows-x86_64",
        .windows_arm64 => "windows-aarch64",
    };
    const is_win = platform.isWindows();
    return .{
        .provider = .grok,
        .platform = platform,
        .executable = if (is_win) "grok.exe" else "grok",
        .source = .{ .grok_unified = .{
            .pointer_name = if (is_win) "latest-windows" else "latest",
            .platform_slug = slug,
            .exe_suffix = if (is_win) ".exe" else "",
        } },
        .sign_in = .{
            .kind = .pty_login,
            .transport = .pipe,
            .login_argv = &.{ "grok", "login" },
            .status_argv = &.{ "grok", "whoami" },
        },
    };
}

fn museRecipe(platform: Platform) Recipe {
    const key: []const u8 = switch (platform) {
        .macos_arm64 => "aarch64_macos",
        .macos_x64 => "x86_macos",
        .linux_x64, .linux_x64_musl => "x86_linux",
        .linux_arm64, .linux_arm64_musl => "aarch64_linux",
        .windows_x64 => "x86_windows",
        .windows_arm64 => "aarch64_windows",
    };
    const is_win = platform.isWindows();
    return .{
        .provider = .muse,
        .platform = platform,
        .executable = if (is_win) "muse.cmd" else "muse",
        .source = .{ .muse_channel = .{
            .launcher_url = if (is_win) "https://api.meta.ai/muse-launcher.ps1" else "https://api.meta.ai/muse-launcher.sh",
            .platform_key = key,
            .is_windows = is_win,
        } },
        .sign_in = .{
            .kind = .pty_login,
            .transport = .pipe,
            .login_argv = &.{ "muse", "login" },
            .status_argv = &.{},
        },
    };
}

fn antigravityRecipe(platform: Platform) Recipe {
    if (platform.isMusl()) {
        return .{
            .provider = .antigravity,
            .platform = platform,
            .executable = "agy",
            .source = .{ .unsupported = "Antigravity is not available on musl Linux." },
            .sign_in = .{ .kind = .none },
        };
    }
    const manifest_url: []const u8 = switch (platform) {
        .macos_arm64 => "https://antigravity-cli-auto-updater-974169037036.us-central1.run.app/manifests/darwin_arm64.json",
        .macos_x64 => "https://antigravity-cli-auto-updater-974169037036.us-central1.run.app/manifests/darwin_amd64.json",
        .linux_x64 => "https://antigravity-cli-auto-updater-974169037036.us-central1.run.app/manifests/linux_amd64.json",
        .linux_arm64 => "https://antigravity-cli-auto-updater-974169037036.us-central1.run.app/manifests/linux_arm64.json",
        .windows_x64 => "https://antigravity-cli-auto-updater-974169037036.us-central1.run.app/manifests/windows_amd64.json",
        .windows_arm64 => "https://antigravity-cli-auto-updater-974169037036.us-central1.run.app/manifests/windows_arm64.json",
        .linux_x64_musl, .linux_arm64_musl => unreachable,
    };
    const is_win = platform.isWindows();
    return .{
        .provider = .antigravity,
        .platform = platform,
        .executable = if (is_win) "agy.exe" else "agy",
        .source = .{ .antigravity_manifest = .{
            .manifest_url = manifest_url,
            .is_windows = is_win,
        } },
        .sign_in = .{
            .kind = .pty_login,
            .transport = .pipe,
            .login_argv = &.{ "agy", "login" },
            .status_argv = &.{ "agy", "login", "--status" },
            .may_need_pasted_code = true,
        },
    };
}

// ---- Checksum & manifest parsers ------------------------------------------

pub fn comptimeHex32(comptime hex: []const u8) [32]u8 {
    return comptime parseHexDigest(32, hex) catch @compileError("invalid comptime sha256 hex");
}

pub fn parseHexDigest(comptime byte_len: usize, raw: []const u8) error{InvalidChecksum}![byte_len]u8 {
    const trimmed = std.mem.trim(u8, raw, &std.ascii.whitespace);
    if (trimmed.len != byte_len * 2) return error.InvalidChecksum;
    var out: [byte_len]u8 = undefined;
    for (0..byte_len) |i| {
        const hi = hexNibble(trimmed[i * 2]) orelse return error.InvalidChecksum;
        const lo = hexNibble(trimmed[i * 2 + 1]) orelse return error.InvalidChecksum;
        out[i] = (@as(u8, hi) << 4) | lo;
    }
    return out;
}

fn hexNibble(byte: u8) ?u4 {
    return switch (byte) {
        '0'...'9' => @intCast(byte - '0'),
        'a'...'f' => @intCast(byte - 'a' + 10),
        'A'...'F' => @intCast(byte - 'A' + 10),
        else => null,
    };
}

/// Parses an npm Subresource Integrity digest (`sha512-<base64>`).
pub fn parseSriSha512(raw: []const u8) error{InvalidChecksum}![64]u8 {
    const trimmed = std.mem.trim(u8, raw, &std.ascii.whitespace);
    const prefix = "sha512-";
    if (!std.mem.startsWith(u8, trimmed, prefix)) return error.InvalidChecksum;
    const encoded = trimmed[prefix.len..];
    const decoder = std.base64.standard.Decoder;
    const decoded_len = decoder.calcSizeForSlice(encoded) catch return error.InvalidChecksum;
    if (decoded_len != 64) return error.InvalidChecksum;
    var out: [64]u8 = undefined;
    decoder.decode(&out, encoded) catch return error.InvalidChecksum;
    return out;
}

/// Parses a `SHA256SUMS` file or single-file `.sha256` sidecar.
/// When `expected_filename` is non-null, matches `<64hex>  [*]<filename>` (or a
/// bare single-line `<64hex>` when the file contains exactly one non-empty line).
pub fn parseSha256Sums(content: []const u8, expected_filename: ?[]const u8) error{InvalidChecksum}![32]u8 {
    var single_bare: ?[32]u8 = null;
    var non_empty_lines: usize = 0;

    var lines = std.mem.splitScalar(u8, content, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (line.len == 0) continue;
        non_empty_lines += 1;

        if (line.len < 64) continue;
        const digest = parseHexDigest(32, line[0..64]) catch continue;
        const rest = std.mem.trimStart(u8, line[64..], " \t");
        if (rest.len == 0) {
            single_bare = digest;
            continue;
        }
        const name = if (rest[0] == '*') rest[1..] else rest;
        const trimmed_name = std.mem.trimEnd(u8, name, " \t");
        const base = if (std.mem.startsWith(u8, trimmed_name, "./")) trimmed_name[2..] else trimmed_name;
        if (expected_filename) |want| {
            if (std.mem.eql(u8, base, want)) return digest;
        } else {
            return digest;
        }
    }

    if (non_empty_lines == 1) {
        if (single_bare) |digest| return digest;
    }
    return error.InvalidChecksum;
}

/// Validates a plain version string contains only safe path characters and starts with a digit.
pub fn validateSafeVersion(raw: []const u8) error{InvalidManifest}![]const u8 {
    const trimmed = std.mem.trim(u8, raw, &std.ascii.whitespace);
    if (trimmed.len == 0 or trimmed.len > 64) return error.InvalidManifest;
    const without_v = if (trimmed[0] == 'v' and trimmed.len > 1) trimmed[1..] else trimmed;
    if (!std.ascii.isDigit(without_v[0])) return error.InvalidManifest;
    for (trimmed) |c| {
        const ok = std.ascii.isAlphanumeric(c) or c == '.' or c == '-' or c == '_' or c == '+';
        if (!ok) return error.InvalidManifest;
    }
    if (std.mem.indexOf(u8, trimmed, "..") != null) return error.InvalidManifest;
    return trimmed;
}

pub const ClaudeManifestEntry = struct {
    sha256: [32]u8,
    size: ?u64,
};

pub fn parseClaudeManifest(allocator: Allocator, json_bytes: []const u8, platform_key: []const u8) !ClaudeManifestEntry {
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, json_bytes, .{});
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidManifest;
    const platforms = parsed.value.object.get("platforms") orelse return error.InvalidManifest;
    if (platforms != .object) return error.InvalidManifest;
    const entry = platforms.object.get(platform_key) orelse return error.PlatformNotInManifest;
    if (entry != .object) return error.InvalidManifest;
    const checksum_val = entry.object.get("checksum") orelse return error.InvalidManifest;
    if (checksum_val != .string) return error.InvalidManifest;
    const sha256 = try parseHexDigest(32, checksum_val.string);
    const size: ?u64 = if (entry.object.get("size")) |sz| switch (sz) {
        .integer => |n| if (n > 0) @intCast(n) else null,
        else => null,
    } else null;
    return .{ .sha256 = sha256, .size = size };
}

pub const CodexReleaseInfo = struct {
    version: []u8,
    package_url: []u8,
    sums_url: []u8,
    sums_sha256: [32]u8,
    package_sha256_hint: ?[32]u8,

    pub fn deinit(self: *CodexReleaseInfo, allocator: Allocator) void {
        allocator.free(self.version);
        allocator.free(self.package_url);
        allocator.free(self.sums_url);
    }
};

pub fn parseCodexRelease(
    allocator: Allocator,
    json_bytes: []const u8,
    package_asset: []const u8,
    sums_asset: []const u8,
) !CodexReleaseInfo {
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, json_bytes, .{});
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidManifest;

    const tag_val = parsed.value.object.get("tag_name") orelse return error.InvalidManifest;
    if (tag_val != .string) return error.InvalidManifest;
    const raw_ver = if (std.mem.startsWith(u8, tag_val.string, "rust-v"))
        tag_val.string["rust-v".len..]
    else if (std.mem.startsWith(u8, tag_val.string, "v"))
        tag_val.string[1..]
    else
        tag_val.string;
    const valid_ver = try validateSafeVersion(raw_ver);

    const assets_val = parsed.value.object.get("assets") orelse return error.InvalidManifest;
    if (assets_val != .array) return error.InvalidManifest;

    var pkg_url: ?[]const u8 = null;
    var pkg_digest: ?[32]u8 = null;
    var sums_url: ?[]const u8 = null;
    var sums_digest: ?[32]u8 = null;

    for (assets_val.array.items) |item| {
        if (item != .object) continue;
        const name = jsonString(item.object, "name") orelse continue;
        const url = jsonString(item.object, "browser_download_url") orelse continue;
        const digest_raw = jsonString(item.object, "digest");
        const digest: ?[32]u8 = if (digest_raw) |d| blk: {
            if (std.mem.startsWith(u8, d, "sha256:")) {
                break :blk parseHexDigest(32, d["sha256:".len..]) catch null;
            }
            break :blk null;
        } else null;

        if (std.mem.eql(u8, name, package_asset)) {
            pkg_url = url;
            pkg_digest = digest;
        } else if (std.mem.eql(u8, name, sums_asset)) {
            sums_url = url;
            sums_digest = digest;
        }
    }

    if (pkg_url == null or sums_url == null or sums_digest == null) return error.PlatformNotInManifest;

    const owned_ver = try allocator.dupe(u8, valid_ver);
    errdefer allocator.free(owned_ver);
    const owned_pkg = try allocator.dupe(u8, pkg_url.?);
    errdefer allocator.free(owned_pkg);
    const owned_sums = try allocator.dupe(u8, sums_url.?);

    return .{
        .version = owned_ver,
        .package_url = owned_pkg,
        .sums_url = owned_sums,
        .sums_sha256 = sums_digest.?,
        .package_sha256_hint = pkg_digest,
    };
}

/// Extracts the release version embedded in `https://cursor.com/install`
/// (`https://downloads.cursor.com/lab/<version>/...`).
pub fn parseCursorInstallVersion(script_body: []const u8) error{InvalidManifest}![]const u8 {
    const marker = "https://downloads.cursor.com/lab/";
    const start_idx = std.mem.indexOf(u8, script_body, marker) orelse return error.InvalidManifest;
    const after = script_body[start_idx + marker.len ..];
    const end_idx = std.mem.indexOfScalar(u8, after, '/') orelse return error.InvalidManifest;
    return validateSafeVersion(after[0..end_idx]);
}

pub const OpencodeLatest = struct {
    version: []u8,
    scope: []u8,

    pub fn deinit(self: *OpencodeLatest, allocator: Allocator) void {
        allocator.free(self.version);
        allocator.free(self.scope);
    }
};

pub fn parseOpencodeLatest(allocator: Allocator, json_bytes: []const u8) !OpencodeLatest {
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, json_bytes, .{});
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidManifest;
    const ver_raw = jsonString(parsed.value.object, "version") orelse return error.InvalidManifest;
    const valid_ver = try validateSafeVersion(ver_raw);

    // Pin the npm publisher strictly to `@opencode` so a tampered pointer on
    // opencode.ai cannot redirect installation to an arbitrary npm scope.
    const pinned_scope = "@opencode";
    if (parsed.value.object.get("metadata")) |meta| {
        if (meta == .object) {
            if (jsonString(meta.object, "package")) |pkg| {
                if (!std.mem.eql(u8, pkg, "@opencode/cli")) return error.InvalidManifest;
            }
        }
    }

    const owned_ver = try allocator.dupe(u8, valid_ver);
    errdefer allocator.free(owned_ver);
    const owned_scope = try allocator.dupe(u8, pinned_scope);
    return .{ .version = owned_ver, .scope = owned_scope };
}

/// Free OpenCode models whose privacy page (`https://opencode.ai/docs/zen/`)
/// explicitly states data is NOT used to train/improve models. Never include
/// `opencode/big-pickle` or any model whose privacy terms allow training.
pub const OPENCODE_NON_TRAINING_FREE_MODELS = [_][:0]const u8{
    OPENCODE_FREE_MODEL,
};

pub fn isOpencodeNonTrainingFreeModel(model: []const u8) bool {
    for (OPENCODE_NON_TRAINING_FREE_MODELS) |allowed| {
        if (std.mem.eql(u8, model, allowed)) return true;
    }
    return false;
}

/// True when `model` belongs to OpenCode's keyless free catalog (models exposed
/// even without a signed-in OpenCode/provider account).
pub fn isOpencodeFreeTierModel(model: []const u8) bool {
    if (!std.mem.startsWith(u8, model, "opencode/")) return false;
    return std.mem.endsWith(u8, model, "-free") or
        std.mem.eql(u8, model, "opencode/big-pickle") or
        isOpencodeNonTrainingFreeModel(model);
}

/// True when `model` comes from a local/self-hosted runtime (such as Ollama or
/// LM Studio) that can appear in OpenCode's live model list without any real
/// OpenCode or cloud provider sign-in.
pub fn isLocalOnlyModel(model: []const u8) bool {
    const slash = std.mem.indexOfScalar(u8, model, '/') orelse return false;
    const prefix = model[0..slash];
    const local_prefixes = [_][]const u8{
        "ollama",
        "lmstudio",
        "lm-studio",
        "local",
        "llamacpp",
        "llama.cpp",
        "llama-cpp",
        "vllm",
        "mlx",
        "koboldcpp",
        "jan",
        "gpt4all",
        "localai",
        "localhost",
    };
    for (local_prefixes) |p| {
        if (std.ascii.eqlIgnoreCase(prefix, p)) return true;
    }
    return false;
}

/// True when `live_models` proves a real cloud/paid sign-in (contains at least
/// one model that is neither OpenCode's keyless free tier nor a local model).
pub fn liveModelsIndicateRealSignIn(live_models: []const [:0]const u8) bool {
    for (live_models) |m| {
        if (!isOpencodeFreeTierModel(m) and !isLocalOnlyModel(m)) return true;
    }
    return false;
}

/// Strictly validates the contents of `opencode-free-accepted`.
/// Accepts a single well-formed `opencode/<model>` line and rejects empty,
/// multi-line, malformed, control-char, or training-enabled (`big-pickle`) files.
pub fn parseOpencodeFreeMarkerStrict(raw: []const u8) ?[]const u8 {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0 or trimmed.len > 128) return null;
    if (std.mem.indexOfAny(u8, trimmed, "\r\n \t") != null) return null;
    if (!std.mem.startsWith(u8, trimmed, "opencode/")) return null;
    const slug = trimmed["opencode/".len..];
    if (slug.len == 0) return null;
    if (std.mem.indexOf(u8, slug, "..") != null) return null;
    for (slug) |c| {
        const ok = std.ascii.isAlphanumeric(c) or c == '.' or c == '-' or c == '_';
        if (!ok) return null;
    }
    if (std.mem.eql(u8, trimmed, "opencode/big-pickle")) return null;
    return trimmed;
}

pub fn readOpencodeFreeMarkerAtAlloc(allocator: Allocator, marker_path: []const u8) ?[]u8 {
    if (marker_path.len == 0) return null;
    var threaded = std.Io.Threaded.init_single_threaded;
    const raw = std.Io.Dir.cwd().readFileAlloc(threaded.io(), marker_path, allocator, .limited(256)) catch return null;
    defer allocator.free(raw);
    const model = parseOpencodeFreeMarkerStrict(raw) orelse return null;
    return allocator.dupe(u8, model) catch null;
}

pub fn readOpencodeFreeMarkerAlloc(allocator: Allocator) ?[]u8 {
    const path = opencodeFreeMarkerPathAlloc(allocator) catch return null;
    defer allocator.free(path);
    return readOpencodeFreeMarkerAtAlloc(allocator, path);
}

/// Pure selector for the default model of a new OpenCode chat (including the
/// very first chat after onboarding).
/// - Without a real sign-in (`has_real_sign_in == false`), NEVER preselects a
///   model that may train on chats (such as `opencode/big-pickle`): returns the
///   recorded non-training free model if valid, else `OPENCODE_FREE_MODEL`.
/// - With a real sign-in (`has_real_sign_in == true`), prefers `preferred_presets`
///   found in `live_models`, else the first non-training model in `live_models`.
pub fn selectDefaultOpencodeModel(
    live_models: []const [:0]const u8,
    preferred_presets: []const [:0]const u8,
    has_real_sign_in: bool,
    recorded_free_model: ?[]const u8,
) [:0]const u8 {
    if (!has_real_sign_in) {
        if (recorded_free_model) |rec| {
            if (isOpencodeNonTrainingFreeModel(rec)) {
                for (live_models) |m| {
                    if (std.mem.eql(u8, m, rec)) return m;
                }
                for (OPENCODE_NON_TRAINING_FREE_MODELS) |allowed| {
                    if (std.mem.eql(u8, allowed, rec)) return allowed;
                }
            }
        }
        for (OPENCODE_NON_TRAINING_FREE_MODELS) |allowed| {
            for (live_models) |m| {
                if (std.mem.eql(u8, m, allowed)) return m;
            }
        }
        return OPENCODE_FREE_MODEL;
    }

    for (preferred_presets) |preset| {
        for (live_models) |m| {
            if (std.mem.eql(u8, m, preset)) return m;
        }
    }
    for (live_models) |m| {
        if (!std.mem.eql(u8, m, "opencode/big-pickle")) return m;
    }
    if (live_models.len > 0) return live_models[0];
    if (preferred_presets.len > 0) return preferred_presets[0];
    return OPENCODE_FREE_MODEL;
}

/// Convenience helper for UI callers (`state/provider_controller.zig`,
/// `state/provider_setup.zig`) that cannot import SQLite directly.
/// Pass `live_models` from OpenCode's live catalog (empty slice when not yet
/// fetched; do NOT pass static paid presets as `live_models`) and `preferred_presets`.
pub fn defaultOpencodeModelForNewChat(
    allocator: Allocator,
    live_models: []const [:0]const u8,
    preferred_presets: []const [:0]const u8,
) [:0]const u8 {
    var has_real_sign_in = liveModelsIndicateRealSignIn(live_models);
    const recorded = readOpencodeFreeMarkerAlloc(allocator);
    defer if (recorded) |r| allocator.free(r);

    // If no live catalog has loaded yet and no free-start marker exists,
    // treat as signed-in only when no free-start opt-in is recorded.
    if (!has_real_sign_in and live_models.len == 0 and recorded == null) {
        has_real_sign_in = true;
    }
    return selectDefaultOpencodeModel(live_models, preferred_presets, has_real_sign_in, recorded);
}

pub const NpmDist = struct {
    tarball_url: []u8,
    sha512: [64]u8,

    pub fn deinit(self: *NpmDist, allocator: Allocator) void {
        allocator.free(self.tarball_url);
    }
};

pub fn parseNpmDist(allocator: Allocator, json_bytes: []const u8) !NpmDist {
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, json_bytes, .{});
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidManifest;
    const dist = parsed.value.object.get("dist") orelse return error.InvalidManifest;
    if (dist != .object) return error.InvalidManifest;
    const tarball = jsonString(dist.object, "tarball") orelse return error.InvalidManifest;
    const integrity = jsonString(dist.object, "integrity") orelse return error.InvalidManifest;
    const sha512 = try parseSriSha512(integrity);
    return .{
        .tarball_url = try allocator.dupe(u8, tarball),
        .sha512 = sha512,
    };
}

pub const PiReleaseInfo = struct {
    version: []u8,
    asset_url: []u8,
    sums_url: []u8,
    asset_sha256_hint: ?[32]u8,

    pub fn deinit(self: *PiReleaseInfo, allocator: Allocator) void {
        allocator.free(self.version);
        allocator.free(self.asset_url);
        allocator.free(self.sums_url);
    }
};

pub fn parsePiRelease(allocator: Allocator, json_bytes: []const u8, asset_name: []const u8) !PiReleaseInfo {
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, json_bytes, .{});
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidManifest;

    const tag = jsonString(parsed.value.object, "tag_name") orelse return error.InvalidManifest;
    const valid_ver = try validateSafeVersion(if (std.mem.startsWith(u8, tag, "v")) tag[1..] else tag);

    const assets_val = parsed.value.object.get("assets") orelse return error.InvalidManifest;
    if (assets_val != .array) return error.InvalidManifest;

    var asset_url: ?[]const u8 = null;
    var asset_digest: ?[32]u8 = null;
    var sums_url: ?[]const u8 = null;

    for (assets_val.array.items) |item| {
        if (item != .object) continue;
        const name = jsonString(item.object, "name") orelse continue;
        const url = jsonString(item.object, "browser_download_url") orelse continue;
        if (std.mem.eql(u8, name, asset_name)) {
            asset_url = url;
            if (jsonString(item.object, "digest")) |d| {
                if (std.mem.startsWith(u8, d, "sha256:")) {
                    asset_digest = parseHexDigest(32, d["sha256:".len..]) catch null;
                }
            }
        } else if (std.mem.eql(u8, name, "SHA256SUMS")) {
            sums_url = url;
        }
    }

    if (asset_url == null or sums_url == null) return error.PlatformNotInManifest;

    const owned_ver = try allocator.dupe(u8, valid_ver);
    errdefer allocator.free(owned_ver);
    const owned_asset = try allocator.dupe(u8, asset_url.?);
    errdefer allocator.free(owned_asset);
    const owned_sums = try allocator.dupe(u8, sums_url.?);
    return .{
        .version = owned_ver,
        .asset_url = owned_asset,
        .sums_url = owned_sums,
        .asset_sha256_hint = asset_digest,
    };
}

pub const MuseChannelInfo = struct {
    version: []u8,
    manifest_url: []u8,

    pub fn deinit(self: *MuseChannelInfo, allocator: Allocator) void {
        allocator.free(self.version);
        allocator.free(self.manifest_url);
    }
};

pub fn parseMuseChannel(allocator: Allocator, json_bytes: []const u8) !MuseChannelInfo {
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, json_bytes, .{});
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidManifest;
    const version = try validateSafeVersion(jsonString(parsed.value.object, "version") orelse return error.InvalidManifest);
    const manifest_url = jsonString(parsed.value.object, "manifest_url") orelse return error.InvalidManifest;
    if (manifest_url.len == 0) return error.InvalidManifest;
    const owned_ver = try allocator.dupe(u8, version);
    errdefer allocator.free(owned_ver);
    return .{
        .version = owned_ver,
        .manifest_url = try allocator.dupe(u8, manifest_url),
    };
}

pub const MuseArtifactInfo = struct {
    url: []u8,
    sha256: [32]u8,
    size: u64,

    pub fn deinit(self: *MuseArtifactInfo, allocator: Allocator) void {
        allocator.free(self.url);
    }
};

pub fn parseMuseManifest(
    allocator: Allocator,
    json_bytes: []const u8,
    expected_version: []const u8,
    platform_key: []const u8,
) !MuseArtifactInfo {
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, json_bytes, .{});
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidManifest;
    const ver = jsonString(parsed.value.object, "version") orelse return error.InvalidManifest;
    if (!std.mem.eql(u8, ver, expected_version)) return error.InvalidManifest;
    const algo = jsonString(parsed.value.object, "checksum_algorithm") orelse return error.InvalidManifest;
    if (!std.mem.eql(u8, algo, "sha256")) return error.InvalidManifest;
    const artifacts = parsed.value.object.get("artifacts") orelse return error.InvalidManifest;
    if (artifacts != .object) return error.InvalidManifest;
    const entry = artifacts.object.get(platform_key) orelse return error.PlatformNotInManifest;
    if (entry != .object) return error.InvalidManifest;
    const url = jsonString(entry.object, "url") orelse return error.InvalidManifest;
    const checksum = jsonString(entry.object, "checksum") orelse return error.InvalidManifest;
    const size_val = entry.object.get("size") orelse return error.InvalidManifest;
    if (size_val != .integer or size_val.integer <= 0) return error.InvalidManifest;
    return .{
        .url = try allocator.dupe(u8, url),
        .sha256 = try parseHexDigest(32, checksum),
        .size = @intCast(size_val.integer),
    };
}

pub const AntigravityManifest = struct {
    version: []u8,
    url: []u8,
    sha512: [64]u8,

    pub fn deinit(self: *AntigravityManifest, allocator: Allocator) void {
        allocator.free(self.version);
        allocator.free(self.url);
    }
};

pub fn parseAntigravityManifest(allocator: Allocator, json_bytes: []const u8) !AntigravityManifest {
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, json_bytes, .{});
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidManifest;
    const ver = try validateSafeVersion(jsonString(parsed.value.object, "version") orelse return error.InvalidManifest);
    const url = jsonString(parsed.value.object, "url") orelse return error.InvalidManifest;
    const sha_hex = jsonString(parsed.value.object, "sha512") orelse return error.InvalidManifest;
    const sha512 = try parseHexDigest(64, sha_hex);
    const owned_ver = try allocator.dupe(u8, ver);
    errdefer allocator.free(owned_ver);
    return .{
        .version = owned_ver,
        .url = try allocator.dupe(u8, url),
        .sha512 = sha512,
    };
}

fn jsonString(object: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const val = object.get(key) orelse return null;
    return if (val == .string) val.string else null;
}

// ---- Tests ----------------------------------------------------------------

test "every provider has recipes for all five primary platforms" {
    const all_providers = [_]Provider{
        .codex,
        .claude,
        .cursor,
        .opencode,
        .pi,
        .fx,
        .grok,
        .muse,
        .antigravity,
    };
    for (all_providers) |provider| {
        for (PRIMARY_PLATFORMS) |platform| {
            const recipe = lookup(provider, platform);
            try std.testing.expectEqual(provider, recipe.provider);
            try std.testing.expectEqual(platform, recipe.platform);
            if (provider == .fx and platform == .windows_x64) {
                try std.testing.expect(!recipe.isSupported());
                try std.testing.expect(recipe.unsupportedReason() != null);
            } else {
                try std.testing.expect(recipe.isSupported());
                try std.testing.expect(recipe.executable.len > 0);
            }
        }
    }
    try std.testing.expect(!lookup(.custom_acp, .linux_x64).isSupported());
    try std.testing.expect(!lookup(.antigravity, .linux_x64_musl).isSupported());
    for (PRIMARY_PLATFORMS) |platform| {
        const node = pinnedNodeArtifact(platform).?;
        try std.testing.expect(std.mem.startsWith(u8, node.url, "https://nodejs.org/dist/v26.15.1/"));
    }

    // OpenCode starts with the non-training free option and uses explicit --method IDs.
    try std.testing.expectEqualStrings("free", OPENCODE_ACCOUNT_CHOICES[0].id);
    try std.testing.expectEqualStrings("Start free, no account", OPENCODE_ACCOUNT_CHOICES[0].label);
    try std.testing.expectEqualStrings("opencode/deepseek-v4.1-flash-free", OPENCODE_FREE_MODEL);
    try std.testing.expect(opencodeLoginArgv("free") == null);
    try std.testing.expect(opencodeLoginArgv("opencode") != null);
    try std.testing.expect(opencodeLoginArgv("openai") != null);

    // Only Pi requires a hidden PTY; the rest work with plain pipes.
    try std.testing.expectEqual(SignInTransport.pty, lookup(.pi, .linux_x64).sign_in.transport);
    try std.testing.expectEqual(SignInTransport.pipe, lookup(.muse, .linux_x64).sign_in.transport);
    try std.testing.expectEqual(SignInTransport.pipe, lookup(.antigravity, .linux_x64).sign_in.transport);
}

test "manifest and checksum parsers handle every provider format" {
    const alloc = std.testing.allocator;

    const sums =
        "60aed37d851e524c262187e4b7a3403ed6a85581f0dbf735a1f71b01467a22b1  fx-linux-x86_64.tar.gz\n" ++
        "993e539ef8b49a0b90e6ea2bf343521af1f340917e4bbeef66c30b71711a0966 *pi-linux-x64.tar.gz\n";
    const fx_hash = try parseSha256Sums(sums, "fx-linux-x86_64.tar.gz");
    try std.testing.expectEqual(@as(u8, 0x60), fx_hash[0]);
    const pi_hash = try parseSha256Sums(sums, "pi-linux-x64.tar.gz");
    try std.testing.expectEqual(@as(u8, 0x99), pi_hash[0]);
    try std.testing.expectError(error.InvalidChecksum, parseSha256Sums(sums, "missing.tar.gz"));

    const sri = try parseSriSha512("sha512-4pfpm0qmYurFPWJe30ev/hw6BTub0mgdLkBgqukTsQxwOh/DIF0erJsB0mSbT6VSMJS8i/ZyHlMOQVAvSfbvRA==");
    try std.testing.expectEqual(@as(u8, 0xe2), sri[0]);
    try std.testing.expectError(error.InvalidChecksum, parseSriSha512("sha256-AAAA"));

    const claude_manifest =
        \\{"platforms":{"linux-x64":{"checksum":"0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef","size":12345}}}
    ;
    const cm = try parseClaudeManifest(alloc, claude_manifest, "linux-x64");
    try std.testing.expectEqual(@as(?u64, 12345), cm.size);
    try std.testing.expectEqual(@as(u8, 0x01), cm.sha256[0]);

    const cursor_script = "DOWNLOAD_URL=\"https://downloads.cursor.com/lab/2026.12.23-045d656/${OS}/${ARCH}/agent-cli-package.tar.gz\"";
    try std.testing.expectEqualStrings("2026.12.23-045d656", try parseCursorInstallVersion(cursor_script));

    var oc = try parseOpencodeLatest(alloc, "{\"version\":\"2.6.7\",\"metadata\":{\"package\":\"@opencode/cli\"}}");
    defer oc.deinit(alloc);
    try std.testing.expectEqualStrings("2.6.7", oc.version);
    try std.testing.expectEqualStrings("@opencode", oc.scope);
    try std.testing.expectError(
        error.InvalidManifest,
        parseOpencodeLatest(alloc, "{\"version\":\"2.6.7\",\"metadata\":{\"package\":\"@evil/cli\"}}"),
    );

    // Free-start marker strictness: junk, multi-line, or big-pickle are rejected.
    try std.testing.expectEqualStrings("opencode/deepseek-v4.1-flash-free", parseOpencodeFreeMarkerStrict("opencode/deepseek-v4.1-flash-free\n").?);
    try std.testing.expect(parseOpencodeFreeMarkerStrict("") == null);
    try std.testing.expect(parseOpencodeFreeMarkerStrict("not-a-model") == null);
    try std.testing.expect(parseOpencodeFreeMarkerStrict("opencode/big-pickle\n") == null);
    try std.testing.expect(parseOpencodeFreeMarkerStrict("opencode/deepseek-v4.1-flash-free\nextra-junk\n") == null);
    try std.testing.expect(parseOpencodeFreeMarkerStrict("anthropic/claude-opus-4-6") == null);

    // Default model for new OpenCode chats: never Big Pickle without a real sign-in.
    const free_catalog = [_][:0]const u8{
        "opencode/big-pickle",
        "opencode/deepseek-v4.1-flash-free",
        "opencode/minimax-m2.5-free",
    };
    const presets = [_][:0]const u8{
        "anthropic/claude-opus-4-6",
        "openai/gpt-5.4",
    };
    // First chat before catalog loads (free start): picks recorded non-training model.
    try std.testing.expectEqualStrings(
        "opencode/deepseek-v4.1-flash-free",
        selectDefaultOpencodeModel(&.{}, &presets, false, OPENCODE_FREE_MODEL),
    );
    // Live free catalog sorted with Big Pickle first: still picks DeepSeek Free.
    try std.testing.expectEqualStrings(
        "opencode/deepseek-v4.1-flash-free",
        selectDefaultOpencodeModel(&free_catalog, &presets, false, OPENCODE_FREE_MODEL),
    );
    // Even if DeepSeek Free is missing from catalog, never preselect Big Pickle.
    const big_pickle_only = [_][:0]const u8{"opencode/big-pickle"};
    try std.testing.expectEqualStrings(
        "opencode/deepseek-v4.1-flash-free",
        selectDefaultOpencodeModel(&big_pickle_only, &presets, false, OPENCODE_FREE_MODEL),
    );
    // Real sign-in wins over free marker and picks preferred paid model.
    const signed_in_catalog = [_][:0]const u8{
        "opencode/big-pickle",
        "anthropic/claude-opus-4-6",
        "opencode/deepseek-v4.1-flash-free",
    };
    try std.testing.expectEqualStrings(
        "anthropic/claude-opus-4-6",
        selectDefaultOpencodeModel(&signed_in_catalog, &presets, true, OPENCODE_FREE_MODEL),
    );

    var dist = try parseNpmDist(alloc, "{\"dist\":{\"tarball\":\"https://registry.npmjs.org/@opencode/cli-linux-x64/-/cli-linux-x64-2.6.7.tgz\",\"integrity\":\"sha512-4pfpm0qmYurFPWJe30ev/hw6BTub0mgdLkBgqukTsQxwOh/DIF0erJsB0mSbT6VSMJS8i/ZyHlMOQVAvSfbvRA==\"}}");
    defer dist.deinit(alloc);
    try std.testing.expect(std.mem.startsWith(u8, dist.tarball_url, "https://registry.npmjs.org/"));

    var muse_ch = try parseMuseChannel(alloc, "{\"version\":\"1.5.5-R11585.1\",\"manifest_url\":\"https://lookaside.facebook.com/m.json\"}");
    defer muse_ch.deinit(alloc);
    try std.testing.expectEqualStrings("1.5.5-R11585.1", muse_ch.version);

    var agy = try parseAntigravityManifest(alloc, "{\"version\":\"1.6.4\",\"url\":\"https://storage.googleapis.com/a.tar.gz\",\"sha512\":\"ec5844c3130cd78b9ccdb10ec9bf6f6ec960933b4cc3efe7c23c6a80b4635591d2a4b3cc9d8e25c5afe0b60adddca3452cbea67112bade42f09240ad5e1d3272\"}");
    defer agy.deinit(alloc);
    try std.testing.expectEqualStrings("1.6.4", agy.version);
    try std.testing.expectEqual(@as(u8, 0xec), agy.sha512[0]);
}

test "OpenCode free start keeps safe model first even with local ollama/lmstudio models" {
    const alloc = std.testing.allocator;
    const presets = [_][:0]const u8{
        "anthropic/claude-opus-4-6",
        "openai/gpt-5.4",
    };
    const free_plus_local = [_][:0]const u8{
        "opencode/big-pickle",
        "opencode/muse-ember-1.1-free",
        "ollama/llama3.2",
        "lmstudio/qwen2.5-coder",
        "opencode/deepseek-v4.1-flash-free",
    };
    // With only free + local models (no real cloud sign-in), safe free model MUST stay first.
    try std.testing.expectEqualStrings(
        OPENCODE_FREE_MODEL,
        defaultOpencodeModelForNewChat(alloc, &free_plus_local, &presets),
    );
    // Even if DeepSeek Free is missing from the free+local catalog, still return OPENCODE_FREE_MODEL.
    const local_without_safe = [_][:0]const u8{
        "opencode/big-pickle",
        "opencode/muse-ember-1.1-free",
        "ollama/llama3.2",
    };
    try std.testing.expectEqualStrings(
        OPENCODE_FREE_MODEL,
        defaultOpencodeModelForNewChat(alloc, &local_without_safe, &presets),
    );
    // Real cloud sign-in alongside local models STILL wins.
    const cloud_plus_local = [_][:0]const u8{
        "ollama/llama3.2",
        "opencode/big-pickle",
        "anthropic/claude-opus-4-6",
        "opencode/deepseek-v4.1-flash-free",
    };
    try std.testing.expectEqualStrings(
        "anthropic/claude-opus-4-6",
        defaultOpencodeModelForNewChat(alloc, &cloud_plus_local, &presets),
    );
}
