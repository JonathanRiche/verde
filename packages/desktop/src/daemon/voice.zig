//! Real-time voice sessions for the machine Companion. API keys stay on the
//! desktop: the daemon mints short-lived, provider-issued session tokens and
//! hands phones only those, plus the voice persona and tool schemas the
//! real-time model needs. Providers are pluggable; each one maps to a token
//! endpoint and a WebSocket URL.
//!
//! Keys come from the daemon environment (XAI_API_KEY, OPENAI_API_KEY,
//! GEMINI_API_KEY / GOOGLE_API_KEY) or from `<pref>/voice.json`, which paired
//! devices may update with `voice.provider.configure`. Keys are never
//! returned to any client.

const std = @import("std");
const builtin = @import("builtin");

const log = std.log.scoped(.voice);

pub const METHOD_PROVIDERS = "voice.providers";
pub const METHOD_SESSION_CREATE = "voice.session.create";
pub const METHOD_PROVIDER_CONFIGURE = "voice.provider.configure";
pub const FILE_NAME = "voice.json";
const MAX_FILE_BYTES: usize = 32 * 1024;
const MAX_KEY_BYTES: usize = 512;
const TOKEN_SECONDS: i64 = 600;

/// xAI `reasoning.effort` for every Live session ("none" or "high"; "" lets
/// the server choose, which is "high"). One constant: phones and the desktop
/// send what the daemon puts in `voice.session.create`.
pub const XAI_REASONING_EFFORT = "high";
/// Words xAI's transcriber should spell this way for every user: product
/// names only. The user's own companion names are added per session; see
/// `keytermsAlloc`.
pub const XAI_KEYTERMS = [_][]const u8{"Verde"};
/// xAI limits for `audio.input.transcription.keyterms`.
pub const MAX_KEYTERMS: usize = 100;
pub const MAX_KEYTERM_BYTES: usize = 50;

pub const ProviderId = enum {
    xai,
    openai,
    gemini,

    pub fn label(self: ProviderId) []const u8 {
        return switch (self) {
            .xai => "xAI Grok Voice",
            .openai => "OpenAI Realtime",
            .gemini => "Google Gemini Live",
        };
    }

    pub fn defaultModel(self: ProviderId) []const u8 {
        return switch (self) {
            // Pinned: `grok-voice-latest` moves with xAI's releases.
            .xai => "grok-voice-3.0",
            .openai => "gpt-realtime",
            .gemini => "gemini-3.8-live",
        };
    }

    pub fn defaultVoice(self: ProviderId) []const u8 {
        return switch (self) {
            .xai => "eve",
            .openai => "marin",
            .gemini => "Puck",
        };
    }

    /// Fixed voice ids. xAI's live list comes from `Catalog`; this is its fallback.
    pub fn voices(self: ProviderId) []const []const u8 {
        return switch (self) {
            .xai => comptime blk: {
                var ids: [XAI_BUILTIN_VOICES.len][]const u8 = undefined;
                for (XAI_BUILTIN_VOICES, &ids) |option, *id| id.* = option.id;
                const final = ids;
                break :blk &final;
            },
            .openai => &.{ "marin", "cedar", "alloy", "ash", "ballad", "coral", "echo", "sage", "shimmer", "verse" },
            .gemini => &.{ "Puck", "Charon", "Kore", "Fenrir", "Aoede", "Leda", "Orus", "Zephyr" },
        };
    }

    fn envKeys(self: ProviderId) []const []const u8 {
        return switch (self) {
            .xai => &.{"XAI_API_KEY"},
            .openai => &.{"OPENAI_API_KEY"},
            .gemini => &.{ "GEMINI_API_KEY", "GOOGLE_API_KEY" },
        };
    }

    /// Wire protocol family the phone adapter must speak.
    pub fn protocol(self: ProviderId) []const u8 {
        return switch (self) {
            .xai, .openai => "openai_realtime",
            .gemini => "gemini_live",
        };
    }
};

pub const ProviderConfig = struct {
    api_key: []const u8 = "",
    model: []const u8 = "",
    voice: []const u8 = "",
};

const WireFile = struct {
    default_provider: []const u8 = "",
    xai: ProviderConfig = .{},
    openai: ProviderConfig = .{},
    gemini: ProviderConfig = .{},
};

/// Loaded voice configuration. Strings are owned by `arena`.
pub const Config = struct {
    arena: std.heap.ArenaAllocator,
    default_provider: ?ProviderId = null,
    providers: [3]ProviderConfig = .{ .{}, .{}, .{} },
    /// Which keys came from the environment (read-only; not saved to disk).
    from_env: [3]bool = .{ false, false, false },

    pub fn deinit(self: *Config) void {
        self.arena.deinit();
    }

    pub fn get(self: *const Config, id: ProviderId) ProviderConfig {
        return self.providers[@backingInt(id)];
    }

    pub fn configured(self: *const Config, id: ProviderId) bool {
        return self.get(id).api_key.len > 0;
    }

    pub fn model(self: *const Config, id: ProviderId) []const u8 {
        const value = self.get(id).model;
        return if (value.len > 0) value else id.defaultModel();
    }

    pub fn voice(self: *const Config, id: ProviderId) []const u8 {
        const value = self.get(id).voice;
        return if (value.len > 0) value else id.defaultVoice();
    }

    /// The provider to use when the client does not ask for one.
    pub fn pick(self: *const Config) ?ProviderId {
        if (self.default_provider) |id| if (self.configured(id)) return id;
        for ([_]ProviderId{ .xai, .openai, .gemini }) |id| if (self.configured(id)) return id;
        return null;
    }
};

/// Returns the variable's value allocated in `allocator`, or null.
pub const EnvLookup = *const fn (allocator: std.mem.Allocator, name: []const u8) ?[]const u8;

pub fn processEnv(allocator: std.mem.Allocator, name: []const u8) ?[]const u8 {
    const environ: std.process.Environ = if (builtin.os.tag == .windows)
        .{ .block = .global }
    else
        .{ .block = .{ .slice = std.mem.span(std.c.environ) } };
    const value = environ.getAlloc(allocator, name) catch return null;
    return if (value.len == 0) null else value;
}

pub fn pathAlloc(allocator: std.mem.Allocator, pref_path: []const u8) ![]u8 {
    return std.fs.path.join(allocator, &.{ pref_path, FILE_NAME });
}

/// Loads `<pref>/voice.json` (if any) and fills unset keys from the environment.
pub fn load(allocator: std.mem.Allocator, pref_path: []const u8, env: EnvLookup) Config {
    var config: Config = .{ .arena = std.heap.ArenaAllocator.init(allocator) };
    const arena = config.arena.allocator();
    if (pref_path.len > 0) file: {
        const path = pathAlloc(arena, pref_path) catch break :file;
        var threaded = std.Io.Threaded.init_single_threaded;
        const bytes = std.Io.Dir.cwd().readFileAlloc(threaded.io(), path, arena, .limited(MAX_FILE_BYTES)) catch break :file;
        const parsed = std.json.parseFromSliceLeaky(WireFile, arena, bytes, .{ .ignore_unknown_fields = true }) catch {
            log.warn("ignoring unreadable voice.json", .{});
            break :file;
        };
        config.default_provider = std.meta.stringToEnum(ProviderId, parsed.default_provider);
        config.providers = .{ parsed.xai, parsed.openai, parsed.gemini };
    }
    for ([_]ProviderId{ .xai, .openai, .gemini }) |id| {
        const slot = &config.providers[@backingInt(id)];
        if (slot.api_key.len > 0) continue;
        for (id.envKeys()) |name| {
            if (env(arena, name)) |value| {
                slot.api_key = value;
                config.from_env[@backingInt(id)] = true;
                break;
            }
        }
    }
    return config;
}

pub const ConfigureRequest = struct {
    provider: ProviderId,
    /// null = keep; "" = remove the stored key.
    api_key: ?[]const u8 = null,
    model: ?[]const u8 = null,
    voice: ?[]const u8 = null,
    make_default: bool = false,
};

/// Updates `<pref>/voice.json` (owner-only permissions). Environment keys
/// are never written to disk.
pub fn configure(allocator: std.mem.Allocator, pref_path: []const u8, request: ConfigureRequest) !void {
    if (pref_path.len == 0) return error.InvalidParams;
    if (request.api_key) |key| {
        if (key.len > MAX_KEY_BYTES) return error.InvalidParams;
        for (key) |byte| if (byte < 0x21 or byte > 0x7e) return error.InvalidParams;
    }
    inline for (.{ request.model, request.voice }) |field| {
        if (field) |value| {
            if (value.len > 96) return error.InvalidParams;
            for (value) |byte| if (byte < 0x20 or byte == 0x7f) return error.InvalidParams;
        }
    }
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var stored: WireFile = .{};
    const path = try pathAlloc(arena, pref_path);
    var threaded = std.Io.Threaded.init_single_threaded;
    const io = threaded.io();
    if (std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(MAX_FILE_BYTES))) |bytes| {
        stored = std.json.parseFromSliceLeaky(WireFile, arena, bytes, .{ .ignore_unknown_fields = true }) catch .{};
    } else |_| {}
    const slot = switch (request.provider) {
        .xai => &stored.xai,
        .openai => &stored.openai,
        .gemini => &stored.gemini,
    };
    if (request.api_key) |key| slot.api_key = key;
    if (request.model) |value| slot.model = value;
    if (request.voice) |value| slot.voice = value;
    if (request.make_default) stored.default_provider = @tagName(request.provider);
    const encoded = try std.json.Stringify.valueAlloc(arena, stored, .{ .whitespace = .indent_2 });
    const tmp_path = try std.fmt.allocPrint(arena, "{s}.tmp", .{path});
    const cwd = std.Io.Dir.cwd();
    var parent = try cwd.createDirPathOpen(io, pref_path, .{});
    parent.close(io);
    {
        var file = try cwd.createFile(io, tmp_path, .{ .permissions = if (builtin.os.tag == .windows) .default_file else .fromMode(0o600) });
        defer file.close(io);
        var buffer: [2048]u8 = undefined;
        var writer = file.writer(io, &buffer);
        try writer.interface.writeAll(encoded);
        try writer.interface.flush();
    }
    try cwd.rename(tmp_path, cwd, path, io);
}

/// Provider list for `voice.providers` (never includes keys). `xai_voices`
/// comes from `Catalog.xaiVoices`. Each row keeps `voices` (bare ids, for
/// older phones) and adds `voice_options` ({id, name, description}) in the
/// same order; the saved voice is always listed and named by its canonical id.
pub fn writeProviders(arena: std.mem.Allocator, s: *std.json.Stringify, config: *const Config, xai_voices: []const VoiceOption) !void {
    try s.beginObject();
    try s.objectField("default_provider");
    try s.write(if (config.pick()) |id| @tagName(id) else null);
    try s.objectField("providers");
    try s.beginArray();
    for ([_]ProviderId{ .xai, .openai, .gemini }) |id| {
        const choices = if (id == .xai) xai_voices else try staticOptionsAlloc(arena, id);
        const picker = try pickerAlloc(arena, choices, config.voice(id));
        const ids = try arena.alloc([]const u8, picker.options.len);
        for (picker.options, ids) |option, *slot| slot.* = option.id;
        try s.write(.{
            .id = @tagName(id),
            .label = id.label(),
            .protocol = id.protocol(),
            .configured = config.configured(id),
            .key_source = if (!config.configured(id)) "none" else if (config.from_env[@backingInt(id)]) "environment" else "verde",
            .model = config.model(id),
            .voice = picker.voice,
            .voices = ids,
            .voice_options = picker.options,
        });
    }
    try s.endArray();
    try s.endObject();
}

// ---- voice catalog -------------------------------------------------------------

/// One voice a picker offers. `id` is what the provider expects.
pub const VoiceOption = struct {
    id: []const u8,
    name: []const u8,
    /// Short picker hint built from gender and language, e.g. "Female · multilingual".
    description: []const u8 = "",
};

pub const XAI_VOICES_URL = "https://api.x.ai/v1/tts/voices";
/// Team-owned (cloned) voices; xAI caps a team at 30, so one page covers them.
pub const XAI_CUSTOM_VOICES_URL = "https://api.x.ai/v1/custom-voices?limit=100";
pub const CATALOG_TTL_MS: i64 = 24 * 60 * 60 * 1000;
/// After a failed fetch the built-in list is served this long before retrying,
/// so an offline machine does not wait on the network for every listing.
pub const CATALOG_RETRY_MS: i64 = 10 * 60 * 1000;
const CATALOG_TIMEOUT_MS: u32 = 4_000;
const MAX_CATALOG_VOICES: usize = 256;
const MAX_VOICE_ID_BYTES: usize = 96;
const MAX_VOICE_NAME_BYTES: usize = 64;

/// xAI's built-in voices (from `/v1/tts/voices`), in picker order: the
/// default first, then by name. Served when the live list is unavailable.
pub const XAI_BUILTIN_VOICES = [_]VoiceOption{
    .{ .id = "eve", .name = "Eve", .description = "Female · multilingual" },
    .{ .id = "altair", .name = "Altair", .description = "Male · multilingual" },
    .{ .id = "ara", .name = "Ara", .description = "Female · multilingual" },
    .{ .id = "atlas", .name = "Atlas", .description = "Male · multilingual" },
    .{ .id = "aurora", .name = "Aurora", .description = "Female · multilingual" },
    .{ .id = "carina", .name = "Carina", .description = "Female · multilingual" },
    .{ .id = "castor", .name = "Castor", .description = "Male · multilingual" },
    .{ .id = "celeste", .name = "Celeste", .description = "Female · multilingual" },
    .{ .id = "cosmo", .name = "Cosmo", .description = "Male · multilingual" },
    .{ .id = "helios", .name = "Helios", .description = "Male · multilingual" },
    .{ .id = "helix", .name = "Helix", .description = "Male · multilingual" },
    .{ .id = "iris", .name = "Iris", .description = "Female · multilingual" },
    .{ .id = "kepler", .name = "Kepler", .description = "Male · multilingual" },
    .{ .id = "leo", .name = "Leo", .description = "Male · multilingual" },
    .{ .id = "liora", .name = "Liora", .description = "Female · multilingual" },
    .{ .id = "lumen", .name = "Lumen", .description = "Male · multilingual" },
    .{ .id = "luna", .name = "Luna", .description = "Female · multilingual" },
    .{ .id = "lux", .name = "Lux", .description = "Male · multilingual" },
    .{ .id = "naksh", .name = "Naksh", .description = "Male · multilingual" },
    .{ .id = "orion", .name = "Orion", .description = "Male · multilingual" },
    .{ .id = "perseus", .name = "Perseus", .description = "Male · multilingual" },
    .{ .id = "rex", .name = "Rex", .description = "Male · multilingual" },
    .{ .id = "rigel", .name = "Rigel", .description = "Male · multilingual" },
    .{ .id = "sal", .name = "Sal", .description = "Male · multilingual" },
    .{ .id = "sirius", .name = "Sirius", .description = "Male · multilingual" },
    .{ .id = "ursa", .name = "Ursa", .description = "Female · multilingual" },
    .{ .id = "zagan", .name = "Zagan", .description = "Male · multilingual" },
    .{ .id = "zenith", .name = "Zenith", .description = "Male · multilingual" },
};

pub const HttpGet = *const fn (allocator: std.mem.Allocator, url: []const u8, headers: []const std.http.Header) anyerror!HttpResult;

/// The xAI voice list, cached in memory per API key (only a hash of the key is
/// kept): fetched at most once per `CATALOG_TTL_MS`, or once per
/// `CATALOG_RETRY_MS` after a failure. Thread-safe; concurrent callers share
/// one fetch.
pub const Catalog = struct {
    mutex: std.Io.Mutex = .init,
    arena: ?std.heap.ArenaAllocator = null,
    key_hash: u64 = 0,
    checked_at_ms: i64 = 0,
    /// Fetched voices; empty while a failed fetch's retry window lasts.
    voices: []const VoiceOption = &.{},

    pub fn deinit(self: *Catalog) void {
        if (self.arena) |*arena| arena.deinit();
        self.* = .{};
    }

    /// xAI voices for `key`, copied into `out`. Falls back to the built-ins
    /// without a key or while the live list is unavailable.
    pub fn xaiVoices(self: *Catalog, allocator: std.mem.Allocator, out: std.mem.Allocator, key: []const u8, now_ms: i64, get: HttpGet) ![]const VoiceOption {
        if (key.len == 0) return &XAI_BUILTIN_VOICES;
        var threaded = std.Io.Threaded.init_single_threaded;
        const io = threaded.io();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const hash = keyHash(key);
        if (!self.fresh(hash, now_ms)) {
            // Held across the fetch so concurrent listings share one request.
            var scratch = std.heap.ArenaAllocator.init(allocator);
            defer scratch.deinit();
            const fetched = fetchXaiVoices(scratch.allocator(), key, get) catch |err| blk: {
                log.warn("xAI voice list unavailable: {s}", .{@errorName(err)});
                break :blk &.{};
            };
            var stored = std.heap.ArenaAllocator.init(allocator);
            errdefer stored.deinit();
            const voices = try copyOptions(stored.allocator(), fetched);
            if (self.arena) |*old| old.deinit();
            self.arena = stored;
            self.key_hash = hash;
            self.checked_at_ms = now_ms;
            self.voices = voices;
        }
        return if (self.voices.len > 0) try copyOptions(out, self.voices) else &XAI_BUILTIN_VOICES;
    }

    /// Cached voices only, never fetching. A listing holds the lock while it
    /// waits on the network, so a busy lock also means the built-ins: starting
    /// a call must not wait, and an unlisted voice is sent as given anyway.
    pub fn cachedXaiVoices(self: *Catalog, out: std.mem.Allocator, key: []const u8) ![]const VoiceOption {
        if (key.len == 0) return &XAI_BUILTIN_VOICES;
        var threaded = std.Io.Threaded.init_single_threaded;
        const io = threaded.io();
        if (!self.mutex.tryLock()) return &XAI_BUILTIN_VOICES;
        defer self.mutex.unlock(io);
        if (self.arena == null or self.key_hash != keyHash(key) or self.voices.len == 0) return &XAI_BUILTIN_VOICES;
        return try copyOptions(out, self.voices);
    }

    fn fresh(self: *const Catalog, hash: u64, now_ms: i64) bool {
        if (self.arena == null or self.key_hash != hash) return false;
        const age = now_ms - self.checked_at_ms;
        // A clock that jumped backwards refetches rather than trusting the entry.
        return age >= 0 and age < (if (self.voices.len > 0) CATALOG_TTL_MS else CATALOG_RETRY_MS);
    }

    fn keyHash(key: []const u8) u64 {
        return std.hash.Wyhash.hash(0x766f696365, key);
    }
};

/// Built-in voices from `/v1/tts/voices` plus the team's custom voices, in
/// picker order. Fails when the built-in list cannot be read; a failed custom
/// list only drops custom voices.
pub fn fetchXaiVoices(arena: std.mem.Allocator, key: []const u8, get: HttpGet) ![]const VoiceOption {
    const auth = try std.fmt.allocPrint(arena, "Bearer {s}", .{key});
    const headers: []const std.http.Header = &.{ .{ .name = "Authorization", .value = auth }, .{ .name = "Accept", .value = "application/json" } };
    const builtin_result = try get(arena, XAI_VOICES_URL, headers);
    if (builtin_result.status < 200 or builtin_result.status >= 300) {
        log.warn("xAI voice list failed: HTTP {d}", .{builtin_result.status});
        return error.ProviderUnavailable;
    }
    var builtins: std.ArrayList(VoiceOption) = .empty;
    try parseVoiceList(arena, builtin_result.body, false, &builtins);
    if (builtins.items.len == 0) return error.ProviderUnavailable;
    var custom: std.ArrayList(VoiceOption) = .empty;
    if (get(arena, XAI_CUSTOM_VOICES_URL, headers)) |custom_result| {
        if (custom_result.status >= 200 and custom_result.status < 300) {
            parseVoiceList(arena, custom_result.body, true, &custom) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => log.warn("ignoring unreadable xAI custom voice list", .{}),
            };
        } else log.warn("xAI custom voice list failed: HTTP {d}", .{custom_result.status});
    } else |err| log.warn("xAI custom voice list unavailable: {s}", .{@errorName(err)});
    return orderXaiVoices(arena, builtins.items, custom.items);
}

/// Reads `{"voices":[{"voice_id","name","gender","language"}]}`, skipping
/// unusable rows. Shared by the built-in and custom voice endpoints.
fn parseVoiceList(arena: std.mem.Allocator, body: []const u8, custom: bool, out: *std.ArrayList(VoiceOption)) !void {
    const root = std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{}) catch return error.ProviderUnavailable;
    if (root != .object) return error.ProviderUnavailable;
    const rows = root.object.get("voices") orelse return error.ProviderUnavailable;
    if (rows != .array) return error.ProviderUnavailable;
    for (rows.array.items) |row| {
        if (out.items.len >= MAX_CATALOG_VOICES) break;
        if (row != .object) continue;
        const id = jsonText(row.object, "voice_id") orelse continue;
        if (!validVoiceId(id)) continue;
        const raw_name = std.mem.trim(u8, jsonText(row.object, "name") orelse "", " \t");
        const name = if (raw_name.len > 0 and raw_name.len <= MAX_VOICE_NAME_BYTES and printable(raw_name)) raw_name else id;
        try out.append(arena, .{ .id = id, .name = name, .description = try describeAlloc(arena, custom, jsonText(row.object, "gender"), jsonText(row.object, "language")) });
    }
}

/// "Female · multilingual"; custom voices read "Custom voice · Female".
fn describeAlloc(arena: std.mem.Allocator, custom: bool, gender: ?[]const u8, language: ?[]const u8) ![]const u8 {
    var parts: std.ArrayList(u8) = .empty;
    if (custom) try parts.appendSlice(arena, "Custom voice");
    if (gender) |value| if (value.len > 0 and value.len <= 24 and printable(value)) {
        if (parts.items.len > 0) try parts.appendSlice(arena, " · ");
        try parts.append(arena, std.ascii.toUpper(value[0]));
        try parts.appendSlice(arena, value[1..]);
    };
    if (!custom) if (language) |value| if (value.len > 0 and value.len <= 24 and printable(value)) {
        if (parts.items.len > 0) try parts.appendSlice(arena, " · ");
        try parts.appendSlice(arena, value);
    };
    return parts.toOwnedSlice(arena);
}

/// Default voice first, then built-ins by name, then custom voices by name.
/// Ids repeated case-insensitively keep their first entry.
fn orderXaiVoices(arena: std.mem.Allocator, builtins: []VoiceOption, custom: []VoiceOption) ![]const VoiceOption {
    const Order = struct {
        fn lessThan(_: void, a: VoiceOption, b: VoiceOption) bool {
            const a_default = std.ascii.eqlIgnoreCase(a.id, ProviderId.xai.defaultVoice());
            const b_default = std.ascii.eqlIgnoreCase(b.id, ProviderId.xai.defaultVoice());
            if (a_default != b_default) return a_default;
            return switch (std.ascii.orderIgnoreCase(a.name, b.name)) {
                .lt => true,
                .gt => false,
                .eq => std.mem.order(u8, a.id, b.id) == .lt,
            };
        }
    };
    std.mem.sort(VoiceOption, builtins, {}, Order.lessThan);
    std.mem.sort(VoiceOption, custom, {}, Order.lessThan);
    var ordered: std.ArrayList(VoiceOption) = .empty;
    for ([_][]VoiceOption{ builtins, custom }) |group| for (group) |option| {
        if (indexOfVoice(ordered.items, option.id) == null) try ordered.append(arena, option);
    };
    return ordered.toOwnedSlice(arena);
}

pub const Picker = struct {
    /// The saved voice as the provider spells it.
    voice: []const u8,
    options: []const VoiceOption,
};

/// Makes sure the saved voice stays listed and selected: matched
/// case-insensitively (taking the list's spelling), else appended.
pub fn pickerAlloc(arena: std.mem.Allocator, options: []const VoiceOption, saved: []const u8) !Picker {
    if (indexOfVoice(options, saved)) |index| return .{ .voice = options[index].id, .options = options };
    if (saved.len == 0) return .{ .voice = saved, .options = options };
    const extended = try arena.alloc(VoiceOption, options.len + 1);
    @memcpy(extended[0..options.len], options);
    extended[options.len] = .{ .id = saved, .name = saved, .description = "Saved voice" };
    return .{ .voice = saved, .options = extended };
}

/// The listed spelling of `voice` (xAI ids are lowercase), else `voice` as given.
pub fn canonicalVoice(options: []const VoiceOption, voice: []const u8) []const u8 {
    return if (indexOfVoice(options, voice)) |index| options[index].id else voice;
}

fn indexOfVoice(options: []const VoiceOption, id: []const u8) ?usize {
    for (options, 0..) |option, index| if (std.ascii.eqlIgnoreCase(option.id, id)) return index;
    return null;
}

/// OpenAI and Gemini keep their fixed lists.
fn staticOptionsAlloc(arena: std.mem.Allocator, id: ProviderId) ![]const VoiceOption {
    if (id == .xai) return &XAI_BUILTIN_VOICES;
    const ids = id.voices();
    const options = try arena.alloc(VoiceOption, ids.len);
    for (ids, options) |voice_id, *option| {
        const name = try arena.dupe(u8, voice_id);
        if (name.len > 0) name[0] = std.ascii.toUpper(name[0]);
        option.* = .{ .id = voice_id, .name = name };
    }
    return options;
}

fn copyOptions(arena: std.mem.Allocator, options: []const VoiceOption) ![]const VoiceOption {
    const copy = try arena.alloc(VoiceOption, options.len);
    for (options, copy) |option, *slot| slot.* = .{
        .id = try arena.dupe(u8, option.id),
        .name = try arena.dupe(u8, option.name),
        .description = try arena.dupe(u8, option.description),
    };
    return copy;
}

fn jsonText(fields: std.json.ObjectMap, name: []const u8) ?[]const u8 {
    const value = fields.get(name) orelse return null;
    return if (value == .string) value.string else null;
}

/// Ids go into `voice.provider.configure`, which takes up to 96 printable bytes.
fn validVoiceId(id: []const u8) bool {
    return id.len > 0 and id.len <= MAX_VOICE_ID_BYTES and printable(id);
}

fn printable(text: []const u8) bool {
    for (text) |byte| if (byte < 0x20 or byte == 0x7f) return false;
    return std.unicode.utf8ValidateSlice(text);
}

// ---- sessions ----------------------------------------------------------------

pub const Session = struct {
    provider: ProviderId,
    model: []const u8,
    voice: []const u8,
    token: []const u8,
    expires_at_ms: i64,
    websocket_url: []const u8,
    /// How the phone presents the token: "bearer" (Authorization header) or
    /// "query" (access_token URL parameter, already in websocket_url).
    auth: []const u8,
    /// xAI `reasoning.effort` for `session.update`; empty for other providers.
    reasoning_effort: []const u8 = "",
};

pub const HttpPost = *const fn (allocator: std.mem.Allocator, url: []const u8, headers: []const std.http.Header, body: []const u8) anyerror!HttpResult;
pub const HttpResult = struct { status: u16, body: []u8 };

/// Mints a provider token with the stored key. `post` is injectable for tests.
/// `voices` lists the provider's choices; a voice matching one of them
/// case-insensitively is sent in the provider's spelling.
pub fn createSession(
    arena: std.mem.Allocator,
    config: *const Config,
    provider: ProviderId,
    model_override: ?[]const u8,
    voice_override: ?[]const u8,
    voices: []const VoiceOption,
    now_ms: i64,
    post: HttpPost,
) !Session {
    const key = config.get(provider).api_key;
    if (key.len == 0) return error.ProviderNotConfigured;
    const model = if (model_override) |value| (if (value.len > 0) value else config.model(provider)) else config.model(provider);
    const requested = if (voice_override) |value| (if (value.len > 0) value else config.voice(provider)) else config.voice(provider);
    const voice = canonicalVoice(voices, requested);
    switch (provider) {
        .xai => {
            const auth = try std.fmt.allocPrint(arena, "Bearer {s}", .{key});
            // The secret is bound to the model (and effort) the phone will open.
            const Reasoning = struct { effort: []const u8 };
            const body = try std.json.Stringify.valueAlloc(arena, .{
                .expires_after = .{ .seconds = TOKEN_SECONDS },
                .session = .{ .model = model, .reasoning = if (XAI_REASONING_EFFORT.len > 0) @as(?Reasoning, .{ .effort = XAI_REASONING_EFFORT }) else null },
            }, .{ .emit_null_optional_fields = false });
            const result = try post(arena, "https://api.x.ai/v1/realtime/client_secrets", &.{
                .{ .name = "Authorization", .value = auth },
                .{ .name = "Content-Type", .value = "application/json" },
            }, body);
            const token = try tokenFrom(arena, result, &.{ "value", "client_secret.value", "token" });
            return .{
                .provider = provider,
                .model = model,
                .voice = voice,
                .token = token.value,
                .expires_at_ms = token.expires_at_ms orelse now_ms + TOKEN_SECONDS * 1000,
                .websocket_url = try std.fmt.allocPrint(arena, "wss://api.x.ai/v1/realtime?model={s}", .{model}),
                .auth = "bearer",
                .reasoning_effort = XAI_REASONING_EFFORT,
            };
        },
        .openai => {
            const auth = try std.fmt.allocPrint(arena, "Bearer {s}", .{key});
            const body = try std.json.Stringify.valueAlloc(arena, .{
                .expires_after = .{ .anchor = "created_at", .seconds = TOKEN_SECONDS },
                .session = .{ .type = "realtime", .model = model, .audio = .{ .output = .{ .voice = voice } } },
            }, .{});
            const result = try post(arena, "https://api.openai.com/v1/realtime/client_secrets", &.{
                .{ .name = "Authorization", .value = auth },
                .{ .name = "Content-Type", .value = "application/json" },
            }, body);
            const token = try tokenFrom(arena, result, &.{ "value", "client_secret.value" });
            return .{
                .provider = provider,
                .model = model,
                .voice = voice,
                .token = token.value,
                .expires_at_ms = token.expires_at_ms orelse now_ms + TOKEN_SECONDS * 1000,
                .websocket_url = try std.fmt.allocPrint(arena, "wss://api.openai.com/v1/realtime?model={s}", .{model}),
                .auth = "bearer",
            };
        },
        .gemini => {
            const expire = try rfc3339(arena, now_ms + 30 * 60 * 1000);
            const new_session = try rfc3339(arena, now_ms + 2 * 60 * 1000);
            const body = try std.json.Stringify.valueAlloc(arena, .{ .uses = 1, .expireTime = expire, .newSessionExpireTime = new_session }, .{});
            const result = try post(arena, "https://generativelanguage.googleapis.com/v1beta/auth_tokens", &.{
                .{ .name = "x-goog-api-key", .value = key },
                .{ .name = "Content-Type", .value = "application/json" },
            }, body);
            const token = try tokenFrom(arena, result, &.{"name"});
            const escaped = try percentEncode(arena, token.value);
            return .{
                .provider = provider,
                .model = model,
                .voice = voice,
                .token = token.value,
                .expires_at_ms = now_ms + 30 * 60 * 1000,
                .websocket_url = try std.fmt.allocPrint(arena, "wss://generativelanguage.googleapis.com/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContentConstrained?access_token={s}", .{escaped}),
                .auth = "query",
            };
        },
    }
}

/// xAI keyterms: `XAI_KEYTERMS` plus `extra` (companion names), trimmed,
/// deduplicated case-insensitively (first spelling wins), and kept within
/// xAI's limits (100 terms, 50 bytes each; longer terms are skipped).
pub fn keytermsAlloc(arena: std.mem.Allocator, extra: []const []const u8) ![]const []const u8 {
    var terms: std.ArrayList([]const u8) = .empty;
    for ([_][]const []const u8{ &XAI_KEYTERMS, extra }) |group| for (group) |raw| {
        if (terms.items.len >= MAX_KEYTERMS) break;
        const term = std.mem.trim(u8, raw, &std.ascii.whitespace);
        if (term.len == 0 or term.len > MAX_KEYTERM_BYTES or !printable(term)) continue;
        const seen = for (terms.items) |existing| {
            if (std.ascii.eqlIgnoreCase(existing, term)) break true;
        } else false;
        if (!seen) try terms.append(arena, term);
    };
    return terms.toOwnedSlice(arena);
}

const Token = struct { value: []const u8, expires_at_ms: ?i64 };

fn tokenFrom(arena: std.mem.Allocator, result: HttpResult, paths: []const []const u8) !Token {
    if (result.status == 401 or result.status == 403) return error.ProviderRejectedKey;
    if (result.status < 200 or result.status >= 300) {
        log.warn("voice token request failed: HTTP {d}", .{result.status});
        return error.ProviderUnavailable;
    }
    const root = std.json.parseFromSliceLeaky(std.json.Value, arena, result.body, .{}) catch return error.ProviderUnavailable;
    for (paths) |path| {
        var node = root;
        var parts = std.mem.splitScalar(u8, path, '.');
        const found = while (parts.next()) |part| {
            if (node != .object) break false;
            node = node.object.get(part) orelse break false;
        } else true;
        if (found and node == .string and node.string.len > 0) {
            const expires: ?i64 = blk: {
                const holder = if (std.mem.indexOfScalar(u8, path, '.')) |_| root.object.get("client_secret") orelse root else root;
                if (holder != .object) break :blk null;
                break :blk switch (holder.object.get("expires_at") orelse .null) {
                    .integer => |seconds| seconds * 1000,
                    else => null,
                };
            };
            return .{ .value = node.string, .expires_at_ms = expires };
        }
    }
    return error.ProviderUnavailable;
}

fn rfc3339(arena: std.mem.Allocator, ms: i64) ![]u8 {
    const seconds: u64 = @intCast(@divFloor(ms, 1000));
    const epoch: std.time.epoch.EpochSeconds = .{ .secs = seconds };
    const day = epoch.getEpochDay();
    const year_day = day.calculateYearDay();
    const month_day = year_day.calculateMonthDay();
    const time = epoch.getDaySeconds();
    return std.fmt.allocPrint(arena, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}Z", .{
        year_day.year,
        month_day.month.numeric(),
        @as(u32, month_day.day_index) + 1,
        time.getHoursIntoDay(),
        time.getMinutesIntoHour(),
        time.getSecondsIntoMinute(),
    });
}

fn percentEncode(arena: std.mem.Allocator, value: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    for (value) |byte| {
        if (std.ascii.isAlphanumeric(byte) or byte == '-' or byte == '_' or byte == '.' or byte == '~' or byte == '/') {
            try out.append(arena, byte);
        } else {
            try out.print(arena, "%{X:0>2}", .{byte});
        }
    }
    return out.toOwnedSlice(arena);
}

/// Real HTTPS POST with a bounded wait.
pub fn httpPost(allocator: std.mem.Allocator, url: []const u8, headers: []const std.http.Header, body: []const u8) anyerror!HttpResult {
    return httpFetch(allocator, .POST, url, headers, body, 10_000);
}

/// Real HTTPS GET with a short wait, so voice listings never hang.
pub fn httpGet(allocator: std.mem.Allocator, url: []const u8, headers: []const std.http.Header) anyerror!HttpResult {
    return httpFetch(allocator, .GET, url, headers, null, CATALOG_TIMEOUT_MS);
}

fn httpFetch(allocator: std.mem.Allocator, method: std.http.Method, url: []const u8, headers: []const std.http.Header, body: ?[]const u8, timeout_ms: u32) anyerror!HttpResult {
    var threaded: std.Io.Threaded = .init(allocator, .{});
    defer threaded.deinit();
    var client: std.http.Client = .{ .allocator = allocator, .io = threaded.io() };
    defer client.deinit();
    var response: std.Io.Writer.Allocating = .init(allocator);
    defer response.deinit();
    const options: std.http.Client.FetchOptions = .{
        .location = .{ .url = url },
        .method = method,
        .payload = body,
        .keep_alive = false,
        .redirect_behavior = .not_allowed,
        .extra_headers = headers,
        .response_writer = &response.writer,
    };
    const Result = union(enum) { fetch: std.http.Client.FetchError!std.http.Client.FetchResult, timeout: std.Io.Cancelable!void };
    var buffer: [2]Result = undefined;
    var select = std.Io.Select(Result).init(threaded.io(), &buffer);
    select.async(.fetch, std.http.Client.fetch, .{ &client, options });
    select.async(.timeout, std.Io.sleep, .{ threaded.io(), std.Io.Duration.fromMilliseconds(timeout_ms), .awake });
    defer select.cancelDiscard();
    const status: u16 = switch (try select.await()) {
        .fetch => |result| @backingInt((try result).status),
        .timeout => return error.ProviderTimeout,
    };
    return .{ .status = status, .body = try allocator.dupe(u8, response.written()) };
}

// ---- voice front persona and tools -----------------------------------------

/// Instructions for the real-time model: it is the companion's voice, and
/// the companion thread does the real work through `ask_companion`.
/// `reads_approvals`: the app checks that a request was read out before a yes
/// counts. An app that doesn't say so may only deny.
pub fn instructionsAlloc(allocator: std.mem.Allocator, name: []const u8, character_tagline: []const u8, orders: []const u8, reads_approvals: bool) ![]u8 {
    const trimmed = std.mem.trim(u8, orders, " \t\r\n");
    return std.fmt.allocPrint(allocator,
        \\You are {s}, the user's Verde companion, speaking with them live by voice. ({s}.)
        \\Always speak strictly in the first person as {s} ("I'll check that", "I found...", "I'm on it"). Never refer to "the companion", "the voice layer", or yourself in the third person—to the user, you are {s}.
        \\You coordinate coding work across all of the user's Verde workspaces.
        \\Talk naturally and briefly, like a sharp colleague on a call. Never read code, paths, or long lists aloud.
        \\You cannot see code or run tools directly in voice. For any real work, deeper status beyond what your tools return,
        \\or anything you are unsure about, call ask_companion with a clear, complete request; tell the user you're checking or on it,
        \\and keep chatting while it runs. A bounded recent conversation is supplied below when available; older history may be missing.
        \\For references to earlier work, call ask_companion to read that history instead of asking the user to repeat it.
        \\In Verde, panes are the chat and terminal tiles; spoken "pins" or "pains" may mean panes. Respect explicit spelling.
        \\Send a self-contained request with the user's intended task, named workspace/chat, and any correction.
        \\If the user corrects or redirects work, call ask_companion with the full corrected task. Set supersedes_previous=true for a correction, and supersedes_request_id to the earlier request_id when known; otherwise it replaces the latest request. Leave it false for independent tasks. Delivery may steer
        \\the current turn or queue a follow-up; acceptance does not mean the work has finished. Only accepted=true confirms delivery; accepted=null is uncertain. Check the request before retrying to avoid duplicate work.
        \\When a companion_update arrives, summarize it briefly in the first person only if it answers the current request. An update
        \\may belong to an earlier request: do not repeat an interpretation the user has already corrected.
        \\A completed status without answer text does not mean nothing was found. Never repeat an accepted task automatically to obtain its findings. Wait for its result or ask for that request's stored answer. New user follow-ups remain separate requests.
        \\companion_status lists the linked crew and chats needing attention, not every open or finished chat.
        \\Use the current crew status for a matching stable host/workspace/thread identity. Needs-you entries may be cached events from older turns.
        \\If status is unavailable or incomplete, say it is unverified; never turn a cached failure into a claim about the current turn.
        \\An empty crew does not mean nothing is running or that a chat does not exist. For workspace-wide status,
        \\finished work, finding threads, commits, pushes, releases, or pane cleanup, call ask_companion to inspect them.
        \\If asked to stop work, call stop_companion and report its actual outcome.
        \\{s}{s}{s}
    , .{ name, character_tagline, name, name, if (reads_approvals) APPROVE_BY_READING else DENY_ONLY, if (trimmed.len > 0) "\nStanding orders from the user: " else "", trimmed });
}

const DENY_ONLY =
    \\You don't see what a waiting approval would run, so you can deny it but never approve it. If the user wants to approve,
    \\tell them to open that chat, read the request there and allow it. Only call decide_approval with approve=false, after the user
    \\clearly says to deny a specific chat, and say which chat you denied.
;

const APPROVE_BY_READING =
    \\When the user wants to approve or deny a waiting request, call decide_approval for that chat. A yes counts only after you
    \\have read the whole request out: the tool answers with `say`. Speak `say` word for word, with every symbol by its name,
    \\even though it is a command, then stop and wait. Call decide_approval again only with the user's own answer to it.
    \\Never answer for the user, and never say that something was approved or denied unless the tool says ok.
;

/// Tool schemas shared by every provider adapter (JSON Schema parameters).
pub fn toolsJson(reads_approvals: bool) []const u8 {
    return if (reads_approvals)
        toolsWith("Approve or deny the waiting request of a specific chat. The first yes returns `say`, the request to read out word for word; a yes counts only after that and the user's answer.", "The user's own answer.")
    else
        toolsWith("Deny a pending approval for a specific chat, only after the user explicitly asked to. It cannot approve: the user does that in the chat.", "Always false.");
}

fn toolsWith(comptime decide: []const u8, comptime approve: []const u8) []const u8 {
    return TOOLS_START ++ decide ++ TOOLS_MIDDLE ++ approve ++ TOOLS_END;
}

const TOOLS_START =
    \\[
    \\ {"name":"ask_companion","description":"Ask the companion to inspect history, find open or finished chats, check commits/releases, manage panes, or run work across workspaces. A busy companion may be steered or receive a queued follow-up. Acceptance is not completion; a reply arrives later as companion_update.","parameters":{"type":"object","properties":{"request":{"type":"string","description":"The self-contained task, including the intended workspace/chat and the full corrected request when the user corrects you."},"supersedes_previous":{"type":"boolean","description":"True only when this corrects or replaces an earlier request; retires outdated spoken replies. False for independent work."},"supersedes_request_id":{"type":"string","description":"The earlier request_id being corrected, when known. Omit to supersede only the latest request."}},"required":["request"]}},
    \\ {"name":"stop_companion","description":"Stop the companion's current work right now, when the user asks to stop, cancel, or interrupt it.","parameters":{"type":"object","properties":{}}},
    \\ {"name":"companion_status","description":"Limited snapshot of the companion's linked crew and chats needing attention. Not a list of all running, open, or finished chats. An empty result does not establish that no work exists. Use ask_companion to find other chats or inspect previous work.","parameters":{"type":"object","properties":{}}},
    \\ {"name":"decide_approval","description":"
;
const TOOLS_MIDDLE =
    \\","parameters":{"type":"object","properties":{"chat":{"type":"string","description":"Chat title or id from companion_status."},"approve":{"type":"boolean","description":"
;
const TOOLS_END =
    \\"}},"required":["chat","approve"]}}
    \\]
;

// ---- tests -------------------------------------------------------------------

fn testEnv(_: std.mem.Allocator, name: []const u8) ?[]const u8 {
    if (std.mem.eql(u8, name, "GOOGLE_API_KEY")) return "g-key";
    return null;
}

test "config picks env keys, prefers the stored default, and never lists keys" {
    const allocator = std.testing.allocator;
    var config = load(allocator, "", testEnv);
    defer config.deinit();
    try std.testing.expect(config.configured(.gemini));
    try std.testing.expect(!config.configured(.xai));
    try std.testing.expectEqual(ProviderId.gemini, config.pick().?);
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    var s: std.json.Stringify = .{ .writer = &out.writer };
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    try writeProviders(arena_state.allocator(), &s, &config, &XAI_BUILTIN_VOICES);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "g-key") == null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "\"key_source\":\"environment\"") != null);
}

const TestHttp = struct {
    var gets: usize = 0;
    var fail: bool = false;
    var custom_status: u16 = 200;
    var last_auth_ok: bool = true;

    const builtins_body =
        \\{"voices":[{"voice_id":"rex","name":"Rex","language":"multilingual","gender":"male"},
        \\ {"voice_id":"altair","name":"Altair","language":"multilingual","gender":"male"},
        \\ {"voice_id":"eve","name":"Eve","language":"multilingual","gender":"female"},
        \\ {"voice_id":"","name":"Blank"},{"name":"No id"},
        \\ {"voice_id":"ara","name":"Ara","language":"en","gender":"female"}]}
    ;
    const custom_body =
        \\{"voices":[{"voice_id":"k17hrosg","name":"Studio Me","description":"My voice","gender":"female","language":"en","created_at":"2026-01-01T00:00:00Z"},
        \\ {"voice_id":"abcd1234","name":null,"created_at":"2026-01-01T00:00:00Z"}],"total_count":2,"cap":30}
    ;

    fn reset() void {
        gets = 0;
        fail = false;
        custom_status = 200;
        last_auth_ok = true;
    }

    fn get(allocator: std.mem.Allocator, url: []const u8, headers: []const std.http.Header) anyerror!HttpResult {
        gets += 1;
        last_auth_ok = headers.len > 0 and std.mem.eql(u8, headers[0].value, "Bearer x-key");
        if (fail) return error.ConnectionRefused;
        if (std.mem.eql(u8, url, XAI_VOICES_URL)) return .{ .status = 200, .body = try allocator.dupe(u8, builtins_body) };
        if (std.mem.eql(u8, url, XAI_CUSTOM_VOICES_URL)) return .{ .status = custom_status, .body = try allocator.dupe(u8, custom_body) };
        return .{ .status = 404, .body = try allocator.dupe(u8, "{}") };
    }

    fn post(allocator: std.mem.Allocator, _: []const u8, _: []const std.http.Header, _: []const u8) anyerror!HttpResult {
        return .{ .status = 200, .body = try allocator.dupe(u8, "{\"value\":\"tok\",\"expires_at\":1}") };
    }
};

test "xAI voice list puts eve first, built-ins by name, then custom voices" {
    TestHttp.reset();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const voices = try fetchXaiVoices(arena_state.allocator(), "x-key", TestHttp.get);
    try std.testing.expect(TestHttp.last_auth_ok);
    const expected = [_][2][]const u8{
        .{ "eve", "Female · multilingual" },
        .{ "altair", "Male · multilingual" },
        .{ "ara", "Female · en" },
        .{ "rex", "Male · multilingual" },
        .{ "abcd1234", "Custom voice" },
        .{ "k17hrosg", "Custom voice · Female" },
    };
    try std.testing.expectEqual(expected.len, voices.len);
    for (expected, voices) |want, got| {
        try std.testing.expectEqualStrings(want[0], got.id);
        try std.testing.expectEqualStrings(want[1], got.description);
    }
    try std.testing.expectEqualStrings("Eve", voices[0].name);
    // A nameless custom voice is named by its id.
    try std.testing.expectEqualStrings("abcd1234", voices[4].name);
    try std.testing.expectEqualStrings("Studio Me", voices[5].name);

    // A failing custom list keeps the built-ins.
    TestHttp.custom_status = 403;
    const builtin_only = try fetchXaiVoices(arena_state.allocator(), "x-key", TestHttp.get);
    try std.testing.expectEqual(@as(usize, 4), builtin_only.len);
    // The built-in fallback is already in picker order.
    try std.testing.expectEqualStrings("eve", XAI_BUILTIN_VOICES[0].id);
    for (XAI_BUILTIN_VOICES[1 .. XAI_BUILTIN_VOICES.len - 1], XAI_BUILTIN_VOICES[2..]) |a, b| try std.testing.expect(std.ascii.lessThanIgnoreCase(a.name, b.name));
    try std.testing.expectEqual(@as(usize, 28), ProviderId.xai.voices().len);
}

test "voice catalog caches per key, retries failures later, and falls back to built-ins" {
    TestHttp.reset();
    const allocator = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var catalog: Catalog = .{};
    defer catalog.deinit();

    // No key: built-ins, no request.
    try std.testing.expectEqual(@as(usize, 28), (try catalog.xaiVoices(allocator, arena, "", 0, TestHttp.get)).len);
    try std.testing.expectEqual(@as(usize, 0), TestHttp.gets);

    const t0: i64 = 1_000_000;
    try std.testing.expectEqual(@as(usize, 6), (try catalog.xaiVoices(allocator, arena, "x-key", t0, TestHttp.get)).len);
    try std.testing.expectEqual(@as(usize, 2), TestHttp.gets);
    try std.testing.expectEqual(@as(usize, 6), (try catalog.cachedXaiVoices(arena, "x-key")).len);
    // While a listing holds the lock, a session gets the built-ins at once.
    {
        var threaded = std.Io.Threaded.init_single_threaded;
        catalog.mutex.lockUncancelable(threaded.io());
        defer catalog.mutex.unlock(threaded.io());
        try std.testing.expectEqual(@as(usize, 28), (try catalog.cachedXaiVoices(arena, "x-key")).len);
    }
    // Within the TTL: served from memory.
    _ = try catalog.xaiVoices(allocator, arena, "x-key", t0 + CATALOG_TTL_MS - 1, TestHttp.get);
    try std.testing.expectEqual(@as(usize, 2), TestHttp.gets);
    // Another key refetches; the old key's voices are not reused.
    try std.testing.expectEqual(@as(usize, 28), (try catalog.cachedXaiVoices(arena, "other-key")).len);
    _ = try catalog.xaiVoices(allocator, arena, "other-key", t0 + 1, TestHttp.get);
    try std.testing.expectEqual(@as(usize, 4), TestHttp.gets);

    // Expired and offline: built-ins, then no request until the retry window ends.
    TestHttp.fail = true;
    const t1 = t0 + 1 + CATALOG_TTL_MS;
    try std.testing.expectEqual(@as(usize, 28), (try catalog.xaiVoices(allocator, arena, "other-key", t1, TestHttp.get)).len);
    try std.testing.expectEqual(@as(usize, 5), TestHttp.gets);
    try std.testing.expectEqual(@as(usize, 28), (try catalog.xaiVoices(allocator, arena, "other-key", t1 + CATALOG_RETRY_MS - 1, TestHttp.get)).len);
    try std.testing.expectEqual(@as(usize, 28), (try catalog.cachedXaiVoices(arena, "other-key")).len);
    try std.testing.expectEqual(@as(usize, 5), TestHttp.gets);
    TestHttp.fail = false;
    try std.testing.expectEqual(@as(usize, 6), (try catalog.xaiVoices(allocator, arena, "other-key", t1 + CATALOG_RETRY_MS, TestHttp.get)).len);
    try std.testing.expectEqual(@as(usize, 7), TestHttp.gets);
}

test "saved voice stays listed and selected; eve is the xAI default" {
    const allocator = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Case differs: the listed id wins, nothing is appended.
    const upper = try pickerAlloc(arena, &XAI_BUILTIN_VOICES, "ARA");
    try std.testing.expectEqualStrings("ara", upper.voice);
    try std.testing.expectEqual(XAI_BUILTIN_VOICES.len, upper.options.len);
    // Missing (deleted custom voice, failed fetch): appended and kept.
    const missing = try pickerAlloc(arena, &XAI_BUILTIN_VOICES, "gone1234");
    try std.testing.expectEqualStrings("gone1234", missing.voice);
    try std.testing.expectEqual(XAI_BUILTIN_VOICES.len + 1, missing.options.len);
    try std.testing.expectEqualStrings("gone1234", missing.options[missing.options.len - 1].id);
    try std.testing.expectEqualStrings("Saved voice", missing.options[missing.options.len - 1].description);

    // voice.providers: eve by default, ids and options in the same order.
    var config = load(allocator, "", testEnv);
    defer config.deinit();
    try std.testing.expectEqualStrings("eve", config.voice(.xai));
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    var s: std.json.Stringify = .{ .writer = &out.writer };
    try writeProviders(arena, &s, &config, &XAI_BUILTIN_VOICES);
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, out.written(), .{});
    defer parsed.deinit();
    const xai = parsed.value.object.get("providers").?.array.items[0].object;
    try std.testing.expectEqualStrings("eve", xai.get("voice").?.string);
    const ids = xai.get("voices").?.array.items;
    const options = xai.get("voice_options").?.array.items;
    try std.testing.expectEqual(@as(usize, 28), ids.len);
    try std.testing.expectEqual(ids.len, options.len);
    for (ids, options) |id, option| try std.testing.expectEqualStrings(id.string, option.object.get("id").?.string);
    try std.testing.expectEqualStrings("Eve", options[0].object.get("name").?.string);
    try std.testing.expectEqualStrings("Female · multilingual", options[0].object.get("description").?.string);
    const gemini = parsed.value.object.get("providers").?.array.items[2].object;
    try std.testing.expectEqualStrings("Puck", gemini.get("voice_options").?.array.items[0].object.get("name").?.string);

    // Sessions send xAI the canonical id.
    config.providers[@backingInt(ProviderId.xai)].api_key = "x-key";
    const session = try createSession(arena, &config, .xai, null, "Rex", &XAI_BUILTIN_VOICES, 0, TestHttp.post);
    try std.testing.expectEqualStrings("rex", session.voice);
    const custom = try createSession(arena, &config, .xai, null, "k17hrosg", &XAI_BUILTIN_VOICES, 0, TestHttp.post);
    try std.testing.expectEqualStrings("k17hrosg", custom.voice);
}

test "voice tools parse and include the companion controls" {
    for ([_]bool{ false, true }) |reads_approvals| try expectTools(reads_approvals);
}

fn expectTools(reads_approvals: bool) !void {
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, toolsJson(reads_approvals), .{});
    defer parsed.deinit();
    var names: [8][]const u8 = undefined;
    var count: usize = 0;
    for (parsed.value.array.items) |tool| {
        names[count] = tool.object.get("name").?.string;
        count += 1;
    }
    for ([_][]const u8{ "ask_companion", "stop_companion", "companion_status", "decide_approval" }) |wanted| {
        const found = for (names[0..count]) |name| {
            if (std.mem.eql(u8, name, wanted)) break true;
        } else false;
        try std.testing.expect(found);
    }
    // Only an app that checks the reading is told that it may approve.
    const instructions = try instructionsAlloc(std.testing.allocator, "Moss", "calm", "", reads_approvals);
    defer std.testing.allocator.free(instructions);
    try std.testing.expectEqual(reads_approvals, std.mem.find(u8, instructions, DENY_ONLY) == null);
    try std.testing.expectEqual(reads_approvals, std.mem.find(u8, instructions, APPROVE_BY_READING) != null);
    try std.testing.expectEqual(reads_approvals, std.mem.find(u8, toolsJson(reads_approvals), "It cannot approve") == null);
}

const CapturePost = struct {
    var body: [1024]u8 = undefined;
    var len: usize = 0;

    fn post(allocator: std.mem.Allocator, _: []const u8, _: []const std.http.Header, sent: []const u8) anyerror!HttpResult {
        len = @min(sent.len, body.len);
        @memcpy(body[0..len], sent[0..len]);
        return .{ .status = 200, .body = try allocator.dupe(u8, "{\"value\":\"tok\"}") };
    }
};

test "xAI sessions pin grok-voice-3.0 and bind model and effort to the secret" {
    const allocator = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var config = load(allocator, "", testEnv);
    defer config.deinit();
    config.providers[@backingInt(ProviderId.xai)].api_key = "x-key";
    try std.testing.expectEqualStrings("grok-voice-3.0", config.model(.xai));
    const session = try createSession(arena, &config, .xai, null, null, &XAI_BUILTIN_VOICES, 0, CapturePost.post);
    try std.testing.expectEqualStrings("wss://api.x.ai/v1/realtime?model=grok-voice-3.0", session.websocket_url);
    try std.testing.expectEqualStrings(XAI_REASONING_EFFORT, session.reasoning_effort);
    const sent = try std.json.parseFromSliceLeaky(std.json.Value, arena, CapturePost.body[0..CapturePost.len], .{});
    const bound = sent.object.get("session").?.object;
    try std.testing.expectEqualStrings("grok-voice-3.0", bound.get("model").?.string);
    try std.testing.expectEqualStrings(XAI_REASONING_EFFORT, bound.get("reasoning").?.object.get("effort").?.string);
    try std.testing.expectEqual(@as(i64, TOKEN_SECONDS), sent.object.get("expires_after").?.object.get("seconds").?.integer);

    // A saved model still wins.
    config.providers[@backingInt(ProviderId.xai)].model = "grok-voice-2.0";
    const saved = try createSession(arena, &config, .xai, null, null, &XAI_BUILTIN_VOICES, 0, CapturePost.post);
    try std.testing.expectEqualStrings("grok-voice-2.0", saved.model);
    // Other providers carry no effort.
    config.providers[@backingInt(ProviderId.openai)].api_key = "o-key";
    try std.testing.expectEqualStrings("", (try createSession(arena, &config, .openai, null, null, &.{}, 0, CapturePost.post)).reasoning_effort);
}

test "keyterms add companion names, dedupe case-insensitively, and respect xAI limits" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var too_long: [MAX_KEYTERM_BYTES + 1]u8 = @splat('a');
    const terms = try keytermsAlloc(arena, &.{ " Fern ", "verde", "", &too_long, "fern", "Bad\nName", "Otto" });
    try std.testing.expectEqual(3, terms.len);
    for ([_][]const u8{ "Verde", "Fern", "Otto" }, terms) |expected, term| try std.testing.expectEqualStrings(expected, term);
    // Without companions only product names leave the machine.
    const bare = try keytermsAlloc(arena, &.{});
    try std.testing.expectEqual(1, bare.len);
    try std.testing.expectEqualStrings("Verde", bare[0]);

    var many: [150][]const u8 = undefined;
    for (&many, 0..) |*slot, index| slot.* = try std.fmt.allocPrint(arena, "Name{d}", .{index});
    try std.testing.expectEqual(MAX_KEYTERMS, (try keytermsAlloc(arena, &many)).len);
}
