//! Provider capabilities, model metadata, and static model options.

const std = @import("std");
const db_types = @import("../db/types.zig");

pub const ReasoningEffort = db_types.ReasoningEffort;
pub const FastMode = db_types.FastMode;
pub const AccessMode = db_types.AccessMode;
pub const ChatRole = db_types.ChatRole;
pub const Provider = db_types.Provider;
pub const Harness = db_types.Harness;

// Built-in model defaults for a new user mirror each CLI's own default, or
// "default"/"auto" where the CLI resolves it per account. Reasoning effort is
// left unset so each CLI applies its model's default effort.
pub const DEFAULT_CODEX_MODEL: [:0]const u8 = "gpt-6.3-astra";
pub const DEFAULT_OPENCODE_MODEL: [:0]const u8 = "opencode/gpt-5.4";
/// The `opus` alias, not Claude Code's `default`: that defers to the account's
/// default model, which can lag the newest Opus (Claude Code 2.1.354 lists it
/// as Opus 5.6 but runs claude-opus-5-5).
pub const DEFAULT_CLAUDE_MODEL: [:0]const u8 = "opus";
pub const DEFAULT_CURSOR_MODEL: [:0]const u8 = "auto";
pub const DEFAULT_PI_MODEL: [:0]const u8 = "default";
pub const DEFAULT_FX_MODEL: [:0]const u8 = "default";
pub const DEFAULT_GROK_MODEL: [:0]const u8 = "default";
pub const DEFAULT_ANTIGRAVITY_MODEL: [:0]const u8 = "default";
pub const DEFAULT_MUSE_MODEL: [:0]const u8 = "muse-wonder-1.0";

/// Claude refs as Verde runs them. Verde stored Claude Code's `default` alias as
/// its own default before switching to `opus`, so stored `default` means
/// Verde's default; the bridge resolves it the same way at send time.
pub fn canonicalClaudeModelRef(ref: []const u8) []const u8 {
    return if (std.mem.eql(u8, ref, "default")) DEFAULT_CLAUDE_MODEL else ref;
}

pub const ModelOption = struct {
    label: [:0]const u8,
    value: ?[:0]const u8 = null,
    /// Shown on picker rows only; the composer pill stays the short label.
    description: ?[:0]const u8 = null,
    /// From OpenCode model metadata (`capabilities.reasoning`); presets default to true.
    reasoning_supported: bool = true,
    /// Sorted OpenCode `variants` keys; owned with the option row (freed in `clearDynamicOpencodeModelOptions`).
    reasoning_variant_keys: ?[][:0]const u8 = null,
    /// Cursor and fx: the model offers a Fast lane.
    cursor_fast_supported: bool = false,
    cursor_reasoning_param_id: ?[:0]const u8 = null,
    cursor_reasoning_values: ?[]const [:0]const u8 = null,
    cursor_reasoning_requires_thinking: bool = false,
    claude_effort_values: ?[]const [:0]const u8 = null,
    /// Codex `model/list` `supportedReasoningEfforts` values for this model.
    codex_effort_values: ?[]const [:0]const u8 = null,
    /// grok catalog efforts for this model; null falls back to every tier
    /// below `max` (static rows and the "Default (grok config)" row).
    grok_effort_values: ?[]const [:0]const u8 = null,
};

pub const OpencodeReasoningMenuRow = struct {
    label: [:0]const u8,
    /// Null selects the default (no `variant` field on the wire).
    variant: ?[:0]const u8,
};

pub const PersistedCursorModelOption = struct {
    label: []const u8,
    value: []const u8,
    fast_supported: bool = false,
    reasoning_param_id: ?[]const u8 = null,
    reasoning_values: ?[]const []const u8 = null,
    reasoning_requires_thinking: bool = false,
};

pub fn persistedCursorModelCacheNeedsRefresh(options: []const PersistedCursorModelOption) bool {
    for (options, 0..) |option, index| {
        if (std.mem.eql(u8, option.value, "composer-2.5-fast") or
            std.mem.eql(u8, option.value, "composer-2-fast"))
        {
            return true;
        }
        for (options[index + 1 ..]) |other| {
            if (std.mem.eql(u8, option.value, other.value)) return true;
        }
    }
    return false;
}

/// Cursor's live catalog includes effort in Grok 4.7 names; the GUI has a separate effort control.
pub fn cursorModelLabel(model_id: []const u8, label: []const u8) []const u8 {
    if (std.mem.eql(u8, model_id, "grok-4.7") or std.mem.startsWith(u8, model_id, "grok-4.7-")) return "Grok 4.7";
    return label;
}

pub fn cursorReasoningValueLabel(value: []const u8) []const u8 {
    if (std.mem.eql(u8, value, "low")) return "Low";
    if (std.mem.eql(u8, value, "medium")) return "Medium";
    if (std.mem.eql(u8, value, "high")) return "High";
    if (std.mem.eql(u8, value, "extra-high") or std.mem.eql(u8, value, "xhigh")) return "Extra High";
    if (std.mem.eql(u8, value, "max")) return "Max";
    if (std.mem.eql(u8, value, "ultra")) return "Ultra";
    if (std.mem.eql(u8, value, "persistent")) return "Persistent";
    if (std.mem.eql(u8, value, "none")) return "None";
    return value;
}

pub fn parseReasoningEffort(value: []const u8) ?ReasoningEffort {
    if (std.mem.eql(u8, value, "minimal")) return .minimal;
    if (std.mem.eql(u8, value, "low")) return .low;
    if (std.mem.eql(u8, value, "medium")) return .medium;
    if (std.mem.eql(u8, value, "high")) return .high;
    if (std.mem.eql(u8, value, "xhigh")) return .xhigh;
    if (std.mem.eql(u8, value, "max")) return .max;
    if (std.mem.eql(u8, value, "ultra")) return .ultra;
    if (std.mem.eql(u8, value, "persistent")) return .persistent;
    return null;
}

pub fn claudeEffortValueLabel(value: []const u8) []const u8 {
    if (std.mem.eql(u8, value, "xhigh")) return "Xhigh";
    if (std.mem.eql(u8, value, "max")) return "Max";
    return cursorReasoningValueLabel(value);
}

pub fn reasoningEffortDisplayLabel(value: ReasoningEffort) []const u8 {
    return switch (value) {
        .minimal => "Minimal",
        .low => "Low",
        .medium => "Medium",
        .high => "High",
        .xhigh => "Xhigh",
        .max => "Max",
        .ultra => "Ultra",
        .persistent => "Persistent",
    };
}

pub const ReasoningOption = struct {
    label: [:0]const u8,
    value: ?ReasoningEffort = null,
};

pub const FastModeOption = struct {
    label: [:0]const u8,
    value: FastMode,
};

pub const AccessModeOption = struct {
    label: [:0]const u8,
    value: AccessMode,
};

pub const OPENCODE_MODEL_OPTIONS = [_]ModelOption{
    .{ .label = "GPT-5.5", .value = "opencode/gpt-5.5" },
    .{ .label = "GPT-5.4", .value = "opencode/gpt-5.4" },
    .{ .label = "Claude Opus 4.7", .value = "opencode/claude-opus-4-7" },
    .{ .label = "Claude Opus 4.6", .value = "opencode/claude-opus-4-6" },
    .{ .label = "Claude Sonnet 4.5", .value = "opencode/claude-sonnet-4-5" },
    .{ .label = "Gemini 3.1 Pro", .value = "opencode/gemini-3.1-pro" },
};

pub const CODEX_STANDARD_EFFORT_VALUES = [_][:0]const u8{ "low", "medium", "high", "xhigh" };
pub const CODEX_MAX_EFFORT_VALUES = [_][:0]const u8{ "low", "medium", "high", "xhigh", "max" };
pub const CODEX_ULTRA_EFFORT_VALUES = [_][:0]const u8{ "low", "medium", "high", "xhigh", "max", "ultra" };
pub const CODEX_PERSISTENT_EFFORT_VALUES = [_][:0]const u8{ "low", "medium", "high", "xhigh", "max", "ultra", "persistent" };

pub const CODEX_MODEL_OPTIONS = [_]ModelOption{
    .{
        .label = "GPT-6.3 Astra",
        .value = DEFAULT_CODEX_MODEL,
        .description = "Our most capable and intuitive model.",
        .codex_effort_values = CODEX_PERSISTENT_EFFORT_VALUES[0..],
    },
    .{ .label = "GPT-6.2 Sol", .value = "gpt-6.2-sol", .codex_effort_values = CODEX_ULTRA_EFFORT_VALUES[0..] },
    .{ .label = "GPT-6.2 Astra", .value = "gpt-6.2-astra", .codex_effort_values = CODEX_ULTRA_EFFORT_VALUES[0..] },
    .{ .label = "GPT-6.1 Terra", .value = "gpt-6.1-terra", .codex_effort_values = CODEX_ULTRA_EFFORT_VALUES[0..] },
    .{ .label = "GPT-6.1 Sol", .value = "gpt-6.1-sol", .codex_effort_values = CODEX_ULTRA_EFFORT_VALUES[0..] },
    .{ .label = "GPT-6 Astra", .value = "gpt-6-astra", .codex_effort_values = CODEX_ULTRA_EFFORT_VALUES[0..] },
    .{ .label = "GPT-6 Sol", .value = "gpt-6-sol", .codex_effort_values = CODEX_ULTRA_EFFORT_VALUES[0..] },
    .{ .label = "GPT-6 Luna", .value = "gpt-6-luna", .codex_effort_values = CODEX_MAX_EFFORT_VALUES[0..] },
    .{ .label = "GPT-5.6 Sol", .value = "gpt-5.6-sol", .codex_effort_values = CODEX_MAX_EFFORT_VALUES[0..] },
    .{ .label = "GPT-5.5", .value = "gpt-5.5", .codex_effort_values = CODEX_STANDARD_EFFORT_VALUES[0..] },
    .{ .label = "GPT-5.6 Terra", .value = "gpt-5.6-terra", .codex_effort_values = CODEX_MAX_EFFORT_VALUES[0..] },
    .{ .label = "GPT-5.6 Luna", .value = "gpt-5.6-luna", .codex_effort_values = CODEX_MAX_EFFORT_VALUES[0..] },
};

const CURSOR_GROK_47_EFFORT_VALUES = [_][:0]const u8{ "low", "medium", "high", "xhigh" };
const CURSOR_GROK_EFFORT_VALUES = [_][:0]const u8{ "low", "medium", "high" };
const CURSOR_GPT_FULL_EFFORT_VALUES = [_][:0]const u8{ "none", "low", "medium", "high", "xhigh", "max" };
const CURSOR_GPT_55_EFFORT_VALUES = [_][:0]const u8{ "none", "low", "medium", "high", "extra-high" };
const CURSOR_GPT_54_EFFORT_VALUES = [_][:0]const u8{ "low", "medium", "high", "xhigh" };
const CURSOR_CLAUDE_EFFORT_VALUES = [_][:0]const u8{ "low", "medium", "high", "xhigh", "max" };

pub const CURSOR_MODEL_OPTIONS = [_]ModelOption{
    .{ .label = "Auto", .value = DEFAULT_CURSOR_MODEL },
    .{ .label = "Grok 4.7", .value = "grok-4.7-medium", .cursor_fast_supported = true, .cursor_reasoning_param_id = "effort", .cursor_reasoning_values = CURSOR_GROK_47_EFFORT_VALUES[0..] },
    .{ .label = "Composer 2.5", .value = "composer-2.5", .cursor_fast_supported = true },
    .{ .label = "Cursor Grok 4.5", .value = "cursor-grok-4.5-high", .cursor_fast_supported = true, .cursor_reasoning_param_id = "effort", .cursor_reasoning_values = CURSOR_GROK_EFFORT_VALUES[0..] },
    .{ .label = "Opus 4.8 Thinking", .value = "claude-opus-4-8-thinking-high", .cursor_fast_supported = true, .cursor_reasoning_param_id = "effort", .cursor_reasoning_values = CURSOR_CLAUDE_EFFORT_VALUES[0..] },
    .{ .label = "GPT-5.6 Sol", .value = "gpt-5.6-sol-medium", .cursor_fast_supported = true, .cursor_reasoning_param_id = "effort", .cursor_reasoning_values = CURSOR_GPT_FULL_EFFORT_VALUES[0..] },
    .{ .label = "GPT-5.5", .value = "gpt-5.5-medium", .cursor_fast_supported = true, .cursor_reasoning_param_id = "effort", .cursor_reasoning_values = CURSOR_GPT_55_EFFORT_VALUES[0..] },
    .{ .label = "Fable 5 Thinking", .value = "claude-fable-5-thinking-high", .cursor_reasoning_param_id = "effort", .cursor_reasoning_values = CURSOR_CLAUDE_EFFORT_VALUES[0..] },
    .{ .label = "Sonnet 5 Thinking", .value = "claude-sonnet-5-thinking-high", .cursor_reasoning_param_id = "effort", .cursor_reasoning_values = CURSOR_CLAUDE_EFFORT_VALUES[0..] },
    .{ .label = "GPT-5.6 Terra", .value = "gpt-5.6-terra-medium", .cursor_fast_supported = true, .cursor_reasoning_param_id = "effort", .cursor_reasoning_values = CURSOR_GPT_FULL_EFFORT_VALUES[0..] },
    .{ .label = "GPT-5.6 Luna", .value = "gpt-5.6-luna-medium", .cursor_fast_supported = true, .cursor_reasoning_param_id = "effort", .cursor_reasoning_values = CURSOR_GPT_FULL_EFFORT_VALUES[0..] },
    .{ .label = "GPT-5.4", .value = "gpt-5.4-medium", .cursor_fast_supported = true, .cursor_reasoning_param_id = "effort", .cursor_reasoning_values = CURSOR_GPT_54_EFFORT_VALUES[0..] },
    .{ .label = "Gemini 3.1 Pro", .value = "gemini-3.1-pro" },
    .{ .label = "Gemini 3.5 Flash", .value = "gemini-3.5-flash" },
    .{ .label = "Kimi K3", .value = "kimi-k3" },
    .{ .label = "GLM 5.2", .value = "glm-5.2-high" },
};

/// Conservative fallback when a dynamic model row does not report its effort tiers.
pub const CLAUDE_STANDARD_EFFORT_VALUES = [_][:0]const u8{ "low", "medium", "high" };
/// Full effort range reported by the Claude Agent SDK for current reasoning models.
pub const CLAUDE_FULL_EFFORT_VALUES = [_][:0]const u8{ "low", "medium", "high", "xhigh", "max" };

/// Static fallback shown until the async bridge `list_models` response replaces it.
/// Keep this mirroring the bridge's list (the SDK's `supportedModels()` with
/// Claude Code's `default` row dropped and `opus` marked as Verde's default) so
/// the picker doesn't flash stale model names while the bridge loads.
pub const CLAUDE_MODEL_OPTIONS = [_]ModelOption{
    .{ .label = "Default (Opus 5.6)", .value = DEFAULT_CLAUDE_MODEL, .reasoning_supported = true, .claude_effort_values = CLAUDE_FULL_EFFORT_VALUES[0..] },
    .{ .label = "Opus 5.6 (1M context)", .value = "opus[1m]", .reasoning_supported = true, .claude_effort_values = CLAUDE_FULL_EFFORT_VALUES[0..] },
    .{ .label = "Fable 5.2", .value = "claude-fable-5-2", .reasoning_supported = true, .claude_effort_values = CLAUDE_FULL_EFFORT_VALUES[0..] },
    .{ .label = "Fable 5.1", .value = "fable[1m]", .reasoning_supported = true, .claude_effort_values = CLAUDE_FULL_EFFORT_VALUES[0..] },
    .{ .label = "Sonnet 5.6", .value = "sonnet", .reasoning_supported = true, .claude_effort_values = CLAUDE_FULL_EFFORT_VALUES[0..] },
    .{ .label = "Haiku 5.5", .value = "haiku", .reasoning_supported = true, .claude_effort_values = CLAUDE_FULL_EFFORT_VALUES[0..] },
    .{ .label = "Opus 5.5", .value = "claude-opus-5-5", .reasoning_supported = true, .claude_effort_values = CLAUDE_FULL_EFFORT_VALUES[0..] },
    .{ .label = "Sonnet 5.5", .value = "claude-sonnet-5-5", .reasoning_supported = true, .claude_effort_values = CLAUDE_FULL_EFFORT_VALUES[0..] },
};

/// Static fallback shown until the async pi `get_available_models` response
/// replaces it. "default" defers to the model configured inside pi itself.
pub const PI_MODEL_OPTIONS = [_]ModelOption{
    .{ .label = "Default (pi config)", .value = DEFAULT_PI_MODEL, .reasoning_supported = true },
    .{ .label = "GPT-5.6 Sol", .value = "openai-codex/gpt-5.6-sol", .reasoning_supported = true },
    .{ .label = "GPT-5.5", .value = "openai-codex/gpt-5.5", .reasoning_supported = true },
    .{ .label = "GPT-5.4 Mini", .value = "openai-codex/gpt-5.4-mini", .reasoning_supported = true },
    .{ .label = "Gemini 3.1 Pro", .value = "google/gemini-3.1-pro-preview", .reasoning_supported = true },
    .{ .label = "Gemini 3.5 Flash", .value = "google/gemini-3.5-flash", .reasoning_supported = true },
};

/// Verde reasoning efforts are a strict subset of pi thinking levels, so every
/// tier is offered; "Default" leaves pi's configured thinking level untouched.
/// Static fallback shown until the async `fx acp` catalog discovery completes.
/// "default" defers to the model persisted inside fx itself (`fx acp` without
/// a --model override). Rows without a probed catalog (`grok_effort_values`
/// null) offer every tier, and the Default row offers Fast: the fx harness
/// skips whatever the session's model turns out not to support.
pub const FX_MODEL_OPTIONS = [_]ModelOption{
    .{ .label = "Default (fx config)", .value = DEFAULT_FX_MODEL, .reasoning_supported = true, .cursor_fast_supported = true },
    // fx's default provider is the Vercel AI Gateway, whose ids are
    // "<vendor>/<model>"; bare Codex-subscription ids (gpt-5.6-sol, ...) get
    // HTTP 403 from the gateway and surface only as "HTTP error".
    .{ .label = "GPT-5.2", .value = "openai/gpt-5.2", .reasoning_supported = true },
    .{ .label = "GPT-5.4 Mini", .value = "openai/gpt-5.4-mini", .reasoning_supported = true },
    .{ .label = "GPT-5.1 Codex", .value = "openai/gpt-5.1-codex", .reasoning_supported = true },
    .{ .label = "Claude Sonnet 5", .value = "anthropic/claude-sonnet-5", .reasoning_supported = true },
};

/// fx reasoning tiers that share Verde's tag names. fx's own `auto` (model
/// default) is the "Default" row; its `ultra` tier has no Verde equivalent.
pub const FX_REASONING_OPTIONS = [_]ReasoningOption{
    .{ .label = "Default", .value = null },
    .{ .label = "Low", .value = .low },
    .{ .label = "Medium", .value = .medium },
    .{ .label = "High", .value = .high },
    .{ .label = "Xhigh", .value = .xhigh },
    .{ .label = "Max", .value = .max },
};

/// True when an fx model accepts `effort`. `option` is the thread's picker
/// row (null for unknown refs): a probed catalog lists the model's tiers, an
/// unprobed row offers every tier, and models without reasoning offer none.
pub fn fxEffortSupported(option: ?ModelOption, effort: ReasoningEffort) bool {
    switch (effort) {
        .low, .medium, .high, .xhigh, .max => {},
        .minimal, .ultra, .persistent => return false,
    }
    const row = option orelse return true;
    if (!row.reasoning_supported) return false;
    const list = row.grok_effort_values orelse return true;
    for (list) |value| {
        if (parseReasoningEffort(value) == effort) return true;
    }
    return false;
}

/// Selected-row index and row count for the fx reasoning gauge: the
/// "Default" row plus each FX_REASONING_OPTIONS tier the model supports.
/// Null when the model has no reasoning control.
pub fn fxReasoningGauge(option: ?ModelOption, selected: ?ReasoningEffort) ?struct { index: usize, count: usize } {
    if (option) |row| if (!row.reasoning_supported) return null;
    var index: usize = 0;
    var count: usize = 0;
    for (FX_REASONING_OPTIONS) |entry| {
        if (entry.value) |effort| {
            if (!fxEffortSupported(option, effort)) continue;
            if (selected != null and selected.? == effort) index = count;
        }
        count += 1;
    }
    if (count <= 1) return null;
    return .{ .index = index, .count = count };
}

/// fx offers Fast per model; the Default row always shows the toggle.
pub fn fxFastSupported(option: ?ModelOption) bool {
    const row = option orelse return false;
    return row.cursor_fast_supported;
}

/// Static fallback shown until the async `agy acp` session catalog arrives.
/// "default" defers to the model agy persisted for the conversation.
pub const ANTIGRAVITY_MODEL_OPTIONS = [_]ModelOption{
    .{ .label = "Default (agy config)", .value = DEFAULT_ANTIGRAVITY_MODEL, .reasoning_supported = true },
    .{ .label = "Gemini 4 Neon", .value = "gemini-4-neon", .reasoning_supported = true, .grok_effort_values = ANTIGRAVITY_NEON_EFFORT_VALUES[0..] },
    .{ .label = "Gemini 4 Carbon", .value = "gemini-4-carbon", .reasoning_supported = true, .grok_effort_values = ANTIGRAVITY_DEFAULT_EFFORT_VALUES[0..] },
    .{ .label = "Gemini 4 Hydrogen", .value = "gemini-4-hydrogen", .reasoning_supported = true, .grok_effort_values = ANTIGRAVITY_NEON_EFFORT_VALUES[0..] },
};

/// agy's thinking tiers when a model row carries no catalog of its own (the
/// "Default" row, or before discovery completes).
const ANTIGRAVITY_DEFAULT_EFFORT_VALUES = [_][:0]const u8{ "low", "medium", "high" };
const ANTIGRAVITY_NEON_EFFORT_VALUES = [_][:0]const u8{ "low", "medium", "high", "xhigh" };

/// agy folds a thinking level into each model id (`gemini-3.8-flash-high`);
/// Verde lists the base model and offers the tiers the catalog reports for
/// it here. "Default" keeps agy's current tier for the conversation.
pub const ANTIGRAVITY_REASONING_OPTIONS = [_]ReasoningOption{
    .{ .label = "Default", .value = null },
    .{ .label = "Low", .value = .low },
    .{ .label = "Medium", .value = .medium },
    .{ .label = "High", .value = .high },
    .{ .label = "Xhigh", .value = .xhigh },
    .{ .label = "Max", .value = .max },
};

/// agy's base model for a folded id: `gemini-3.8-flash-high` ->
/// `gemini-3.8-flash`. Ids without a tier suffix are returned unchanged.
pub fn antigravityBaseModelRef(ref: []const u8) []const u8 {
    for ([_][]const u8{ "low", "medium", "high", "xhigh", "max" }) |tier| {
        if (ref.len > tier.len + 1 and std.mem.endsWith(u8, ref, tier) and ref[ref.len - tier.len - 1] == '-') {
            return ref[0 .. ref.len - tier.len - 1];
        }
    }
    return ref;
}

test "antigravityBaseModelRef strips agy's folded thinking tier" {
    try std.testing.expectEqualStrings("gemini-3.8-flash", antigravityBaseModelRef("gemini-3.8-flash-high"));
    try std.testing.expectEqualStrings("gemini-3.8-flash", antigravityBaseModelRef("gemini-3.8-flash"));
    try std.testing.expectEqualStrings("claude-sonnet-4-6", antigravityBaseModelRef("claude-sonnet-4-6"));
    try std.testing.expectEqualStrings("default", antigravityBaseModelRef("default"));
}

/// True when an agy model row offers `effort`: its catalog tiers, else agy's
/// usual low/medium/high.
pub fn antigravityEffortSupported(values: ?[]const [:0]const u8, effort: ReasoningEffort) bool {
    if (effort == .minimal) return false;
    const list = values orelse ANTIGRAVITY_DEFAULT_EFFORT_VALUES[0..];
    for (list) |value| {
        if (parseReasoningEffort(value) == effort) return true;
    }
    return false;
}

/// Selected-row index and row count for the agy reasoning gauge.
pub fn antigravityReasoningGauge(values: ?[]const [:0]const u8, selected: ?ReasoningEffort) struct { index: usize, count: usize } {
    var index: usize = 0;
    var count: usize = 0;
    for (ANTIGRAVITY_REASONING_OPTIONS) |option| {
        if (option.value) |effort| {
            if (!antigravityEffortSupported(values, effort)) continue;
            if (selected != null and selected.? == effort) index = count;
        }
        count += 1;
    }
    return .{ .index = index, .count = count };
}

/// Static fallback shown until the async `grok agent stdio` initialize
/// handshake reports the live catalog. "default" defers to the model persisted
/// inside grok itself (no `--model` override).
pub const GROK_MODEL_OPTIONS = [_]ModelOption{
    .{ .label = "Default (grok config)", .value = DEFAULT_GROK_MODEL, .reasoning_supported = true },
    .{ .label = "Grok 4.7", .value = "grok-4.7", .reasoning_supported = true },
    .{ .label = "Grok 4.7 Fast", .value = "grok-4.7-build-fast", .reasoning_supported = true },
    .{ .label = "Grok 4.6", .value = "grok-4.6", .reasoning_supported = true },
    .{ .label = "Grok 4.5", .value = "grok-4.5", .reasoning_supported = true },
};

const MUSE_CONTRIBUTOR_DESCRIPTION: [:0]const u8 = "Your content, including inter-session messages, may be used for product improvement.";
const MUSE_SUBSCRIPTION_DESCRIPTION: [:0]const u8 = "Requires a Muse Code Power or Maximum subscription.";

/// Static fallback until Muse's `model/list` MSP response is available.
/// Labels match the TUI catalog (`displayLabel` / `modelId`).
pub const MUSE_MODEL_OPTIONS = [_]ModelOption{
    .{ .label = "muse-wonder-1.0", .value = DEFAULT_MUSE_MODEL, .reasoning_supported = true },
    .{
        .label = "muse-wonder-full-1.0",
        .value = "muse-wonder-full-1.0",
        .description = MUSE_SUBSCRIPTION_DESCRIPTION,
        .reasoning_supported = true,
    },
    .{ .label = "muse-ember-1.0", .value = "muse-ember-1.0", .reasoning_supported = true },
    .{ .label = "muse-spark-1.3", .value = "muse-spark-1.3", .reasoning_supported = true },
    .{
        .label = "muse-spark-1.3-contributor",
        .value = "muse-spark-1.3-contributor",
        .description = MUSE_CONTRIBUTOR_DESCRIPTION,
        .reasoning_supported = true,
    },
    .{ .label = "muse-spark-1.2", .value = "muse-spark-1.2", .reasoning_supported = true },
    .{
        .label = "muse-spark-1.2-contributor",
        .value = "muse-spark-1.2-contributor",
        .description = MUSE_CONTRIBUTOR_DESCRIPTION,
        .reasoning_supported = true,
    },
};

pub const PI_REASONING_OPTIONS = [_]ReasoningOption{
    .{ .label = "Default", .value = null },
    .{ .label = "Low", .value = .low },
    .{ .label = "Medium", .value = .medium },
    .{ .label = "High", .value = .high },
    .{ .label = "Xhigh", .value = .xhigh },
    .{ .label = "Max", .value = .max },
};

pub fn piEffortSupported(effort: ReasoningEffort) bool {
    return switch (effort) {
        .low, .medium, .high, .xhigh, .max => true,
        .minimal, .ultra, .persistent => false,
    };
}

/// grok advertises per-model reasoning efforts capped at `xhigh`; Verde's
/// `max` tier is not offered. "Default" leaves grok's persisted effort untouched.
pub const GROK_REASONING_OPTIONS = [_]ReasoningOption{
    .{ .label = "Default", .value = null },
    .{ .label = "Low", .value = .low },
    .{ .label = "Medium", .value = .medium },
    .{ .label = "High", .value = .high },
    .{ .label = "Xhigh", .value = .xhigh },
};

/// True when a grok model accepts `effort`: the catalog list when the model
/// reported one, otherwise every tier up to xhigh (grok has no max tier).
pub fn grokEffortSupported(values: ?[]const [:0]const u8, effort: ReasoningEffort) bool {
    switch (effort) {
        .minimal, .ultra, .persistent => return false,
        else => {},
    }
    const list = values orelse return effort != .max;
    for (list) |value| {
        if (parseReasoningEffort(value) == effort) return true;
    }
    return false;
}

/// Selected-row index and row count for the grok reasoning gauge: the
/// "Default" row plus each GROK_REASONING_OPTIONS tier the model supports.
pub fn grokReasoningGauge(values: ?[]const [:0]const u8, selected: ?ReasoningEffort) struct { index: usize, count: usize } {
    var index: usize = 0;
    var count: usize = 0;
    for (GROK_REASONING_OPTIONS) |option| {
        if (option.value) |effort| {
            if (!grokEffortSupported(values, effort)) continue;
            if (selected != null and selected.? == effort) index = count;
        }
        count += 1;
    }
    return .{ .index = index, .count = count };
}

/// Muse calls its highest protocol tier `ultra`; Verde persists the existing
/// `max` enum value and the Muse transport maps that value to `ultra`.
pub const MUSE_REASONING_OPTIONS = [_]ReasoningOption{
    .{ .label = "Default", .value = null },
    .{ .label = "Low", .value = .low },
    .{ .label = "Medium", .value = .medium },
    .{ .label = "High", .value = .high },
    .{ .label = "Xhigh", .value = .xhigh },
    .{ .label = "Ultra", .value = .max },
};

pub const MUSE_EMBER_REASONING_OPTIONS = [_]ReasoningOption{
    .{ .label = "Default", .value = null },
    .{ .label = "Minimal", .value = .minimal },
    .{ .label = "Low", .value = .low },
    .{ .label = "Medium", .value = .medium },
    .{ .label = "High", .value = .high },
    .{ .label = "Xhigh", .value = .xhigh },
    .{ .label = "Max", .value = .max },
};

pub fn museReasoningOptions(model: ?[]const u8) []const ReasoningOption {
    if (model) |id| if (std.mem.eql(u8, id, "muse-ember-1.0")) return &MUSE_EMBER_REASONING_OPTIONS;
    return &MUSE_REASONING_OPTIONS;
}

pub fn museEffortSupported(model: ?[]const u8, effort: ReasoningEffort) bool {
    for (museReasoningOptions(model)) |option| if (option.value == effort) return true;
    return false;
}

pub const CODEX_REASONING_OPTIONS = [_]ReasoningOption{
    .{ .label = "Default", .value = null },
    .{ .label = "Low", .value = .low },
    .{ .label = "Medium", .value = .medium },
    .{ .label = "High", .value = .high },
    .{ .label = "Xhigh", .value = .xhigh },
};

pub const CODEX_MAX_REASONING_OPTIONS = CODEX_REASONING_OPTIONS ++ [_]ReasoningOption{
    .{ .label = "Max", .value = .max },
};

pub const CODEX_ULTRA_REASONING_OPTIONS = CODEX_MAX_REASONING_OPTIONS ++ [_]ReasoningOption{
    .{ .label = "Ultra", .value = .ultra },
};

pub const CODEX_PERSISTENT_REASONING_OPTIONS = CODEX_ULTRA_REASONING_OPTIONS ++ [_]ReasoningOption{
    .{ .label = "Persistent", .value = .persistent },
};

/// Returns the reasoning efforts supported by the selected Codex model.
pub fn codexReasoningOptions(model_ref: ?[]const u8) []const ReasoningOption {
    const model = model_ref orelse DEFAULT_CODEX_MODEL;
    if (std.mem.eql(u8, model, "gpt-6.3-astra")) {
        return CODEX_PERSISTENT_REASONING_OPTIONS[0..];
    }
    if (std.mem.eql(u8, model, "gpt-6.2-sol") or
        std.mem.eql(u8, model, "gpt-6.2-astra") or
        std.mem.eql(u8, model, "gpt-6.1-terra") or
        std.mem.eql(u8, model, "gpt-6.1-sol") or
        std.mem.eql(u8, model, "gpt-6-astra") or
        std.mem.eql(u8, model, "gpt-6-sol"))
    {
        return CODEX_ULTRA_REASONING_OPTIONS[0..];
    }
    if (std.mem.eql(u8, model, "gpt-6-luna") or
        std.mem.eql(u8, model, "gpt-5.6-sol") or
        std.mem.eql(u8, model, "gpt-5.6-terra") or
        std.mem.eql(u8, model, "gpt-5.6-luna"))
    {
        return CODEX_MAX_REASONING_OPTIONS[0..];
    }
    return CODEX_REASONING_OPTIONS[0..];
}

pub fn codexEffortSupported(option: ?ModelOption, model_ref: ?[]const u8, effort: ReasoningEffort) bool {
    if (option) |row| {
        if (!row.reasoning_supported) return false;
        if (row.codex_effort_values) |values| {
            for (values) |value| {
                if (parseReasoningEffort(value) == effort) return true;
            }
            return false;
        }
    }
    for (codexReasoningOptions(model_ref)) |entry| {
        if (entry.value == effort) return true;
    }
    return false;
}

pub fn codexReasoningGauge(
    option: ?ModelOption,
    model_ref: ?[]const u8,
    selected: ?ReasoningEffort,
) ?struct { index: usize, count: usize } {
    if (option) |row| {
        if (!row.reasoning_supported) return null;
        if (row.codex_effort_values) |values| {
            var index: usize = 0;
            var count: usize = 1; // "Default" row at index 0.
            for (values) |value| {
                const effort = parseReasoningEffort(value) orelse continue;
                if (selected != null and selected.? == effort) index = count;
                count += 1;
            }
            if (count <= 1) return null;
            return .{ .index = index, .count = count };
        }
    }
    const options = codexReasoningOptions(model_ref);
    var index: usize = 0;
    for (options, 0..) |entry, idx| {
        if (entry.value != null and selected != null and entry.value.? == selected.?) {
            index = idx;
            break;
        }
    }
    return .{ .index = index, .count = options.len };
}

pub const CODEX_FAST_MODE_OPTIONS = [_]FastModeOption{
    .{ .label = "Off", .value = .off },
    .{ .label = "On", .value = .on },
};

pub const CODEX_ACCESS_MODE_OPTIONS = [_]AccessModeOption{
    .{ .label = "Full access", .value = .full_access },
    .{ .label = "Supervised", .value = .supervised },
};

test "Muse Ember effort choices preserve older models and default" {
    try std.testing.expectEqualStrings("muse-wonder-1.0", DEFAULT_MUSE_MODEL);
    const ember = museReasoningOptions("muse-ember-1.0");
    try std.testing.expectEqual(@as(usize, 7), ember.len);
    try std.testing.expectEqual(ReasoningEffort.minimal, ember[1].value.?);
    try std.testing.expectEqualStrings("Max", ember[6].label);
    const wonder = museReasoningOptions(DEFAULT_MUSE_MODEL);
    try std.testing.expectEqual(@as(usize, 6), wonder.len);
    try std.testing.expectEqualStrings("Ultra", wonder[5].label);
    try std.testing.expect(!museEffortSupported(DEFAULT_MUSE_MODEL, .minimal));
    try std.testing.expect(museEffortSupported("muse-ember-1.0", .minimal));
}

test "GPT-6.3 Astra Codex default and effort ranges" {
    try std.testing.expectEqualStrings("gpt-6.3-astra", DEFAULT_CODEX_MODEL);
    try std.testing.expectEqualStrings(DEFAULT_CODEX_MODEL, CODEX_MODEL_OPTIONS[0].value.?);

    const astra_opt = CODEX_MODEL_OPTIONS[0];
    try std.testing.expect(codexEffortSupported(astra_opt, "gpt-6.3-astra", .ultra));
    try std.testing.expect(codexEffortSupported(astra_opt, "gpt-6.3-astra", .persistent));
    try std.testing.expect(!codexEffortSupported(astra_opt, "gpt-6.3-astra", .minimal));
    try std.testing.expectEqual(CODEX_PERSISTENT_REASONING_OPTIONS.len, codexReasoningOptions("gpt-6.3-astra").len);
    try std.testing.expectEqualStrings("Persistent", codexReasoningOptions("gpt-6.3-astra")[CODEX_PERSISTENT_REASONING_OPTIONS.len - 1].label);

    try std.testing.expect(codexEffortSupported(null, "gpt-6.2-sol", .ultra));
    try std.testing.expect(!codexEffortSupported(null, "gpt-6.2-sol", .persistent));
    try std.testing.expectEqual(CODEX_ULTRA_REASONING_OPTIONS.len, codexReasoningOptions("gpt-6.2-sol").len);

    try std.testing.expect(codexEffortSupported(null, "gpt-6-luna", .max));
    try std.testing.expect(!codexEffortSupported(null, "gpt-6-luna", .ultra));
    try std.testing.expectEqual(CODEX_MAX_REASONING_OPTIONS.len, codexReasoningOptions("gpt-6-luna").len);

    try std.testing.expect(codexEffortSupported(null, "gpt-5.5", .xhigh));
    try std.testing.expect(!codexEffortSupported(null, "gpt-5.5", .max));
    try std.testing.expectEqual(CODEX_REASONING_OPTIONS.len, codexReasoningOptions("gpt-5.5").len);

    // Non-Codex effort helpers must reject Codex-only ultra/persistent tiers.
    try std.testing.expect(!piEffortSupported(.ultra));
    try std.testing.expect(!piEffortSupported(.persistent));
    try std.testing.expect(piEffortSupported(.max));
    try std.testing.expect(!fxEffortSupported(null, .ultra));
    try std.testing.expect(!fxEffortSupported(null, .persistent));
    try std.testing.expect(!grokEffortSupported(null, .ultra));
    try std.testing.expect(!grokEffortSupported(null, .persistent));
}

test "Claude default is the opus row and stored default resolves to it" {
    try std.testing.expectEqualStrings("opus", DEFAULT_CLAUDE_MODEL);
    try std.testing.expectEqualStrings("opus", canonicalClaudeModelRef("default"));
    for ([_][]const u8{ "opus", "opus[1m]", "sonnet", "claude-opus-5-5", "claude-sonnet-5-5", "claude-opus-5-6" }) |ref| {
        try std.testing.expectEqualStrings(ref, canonicalClaudeModelRef(ref));
    }
    try std.testing.expectEqualStrings(DEFAULT_CLAUDE_MODEL, CLAUDE_MODEL_OPTIONS[0].value.?);
    try std.testing.expectEqualStrings("Default (Opus 5.6)", CLAUDE_MODEL_OPTIONS[0].label);
    var opus_rows: usize = 0;
    for (CLAUDE_MODEL_OPTIONS) |option| {
        const value = option.value.?;
        // Claude Code's `default` may run an older Opus, so it is not offered.
        try std.testing.expect(!std.mem.eql(u8, value, "default"));
        if (std.mem.eql(u8, value, "opus")) opus_rows += 1;
        if (std.mem.startsWith(u8, option.label, "Default")) try std.testing.expectEqualStrings("opus", value);
    }
    try std.testing.expectEqual(@as(usize, 1), opus_rows);
}
