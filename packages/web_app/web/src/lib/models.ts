/// Static provider model/reasoning pickers for the web composer.
///
/// Mirrors the desktop tables in packages/desktop/src/state/provider_models.zig
/// (OPENCODE/CODEX/CURSOR/CLAUDE_MODEL_OPTIONS + effort values). The desktop
/// augments these with dynamic OpenCode/Cursor/Claude metadata fetched through
/// provider bridges; the detached web client only has the daemon store, so it
/// ships the same static fallback lists. Keep them in sync when the desktop
/// tables change.

export interface EffortOption {
  label: string
  /// Null selects the provider default (no reasoning_effort stored).
  value: string | null
}

export interface ModelOption {
  label: string
  value: string
  /// Picker-only catalog blurb; the composer pill stays the short label.
  description?: string
  /// Effort menu for this model; undefined hides the effort picker.
  efforts?: EffortOption[]
  /// OpenCode reasoning variant keys; undefined hides the variant picker.
  variants?: string[]
  /// Cursor only; Codex supports Fast for every model.
  fast_supported?: boolean
}

/// One row of the daemon's provider.models.list result (harness ModelInfo).
export interface DynamicModelRow {
  provider_id?: string
  model_id: string
  model_name?: string
  description?: string | null
  reasoning_supported?: boolean
  reasoning_variant_keys?: string[] | null
  claude_effort_values?: string[] | null
  cursor_fast_supported?: boolean
  cursor_reasoning_values?: string[] | null
  /// Per-model effort tiers (grok, and agy's thinking levels for Antigravity).
  grok_effort_values?: string[] | null
  /// Per-model effort tiers reported by Codex (`model/list` supportedReasoningEfforts).
  codex_effort_values?: string[] | null
}

/// Convert a daemon catalog into picker options, mirroring how the desktop
/// populates its dynamic option lists per provider.
export function dynamicModelOptions(provider: string, rows: DynamicModelRow[]): ModelOption[] {
  const options: ModelOption[] = []
  for (const row of rows) {
    if (!row.model_id) continue
    const label = row.model_name || row.model_id
    if (provider === 'opencode') {
      // OpenCode model refs are "<provider_id>/<model_id>" like the static table.
      const value = row.provider_id ? `${row.provider_id}/${row.model_id}` : row.model_id
      options.push({
        label,
        value,
        ...(row.reasoning_variant_keys?.length ? { variants: row.reasoning_variant_keys } : {}),
      })
    } else if (provider === 'codex') {
      const staticMatch = CODEX_MODELS.find((option) => option.value === row.model_id)
      const efforts = row.codex_effort_values?.length
        ? [DEFAULT_EFFORT, ...row.codex_effort_values.map((value) => ({ label: effortLabel(value), value }))]
        : (staticMatch?.efforts ?? CODEX_MAX_EFFORTS)
      options.push({
        label,
        value: row.model_id,
        ...(row.description ? { description: row.description } : {}),
        ...(row.reasoning_supported !== false ? { efforts } : {}),
      })
    } else if (provider === 'claude') {
      const effort_values = row.claude_effort_values?.length
        ? row.claude_effort_values
        : row.reasoning_supported !== false
          ? ['low', 'medium', 'high']
          : []
      options.push({
        label,
        value: row.model_id,
        ...(effort_values.length
          ? {
              efforts: [
                DEFAULT_EFFORT,
                ...effort_values.map((value) => ({ label: effortLabel(value), value })),
              ],
            }
          : {}),
      })
    } else if (provider === 'cursor') {
      options.push({
        label,
        value: row.model_id,
        ...(row.cursor_reasoning_values?.length ? { variants: row.cursor_reasoning_values } : {}),
        ...(row.cursor_fast_supported ? { fast_supported: true } : {}),
      })
    } else if (provider === 'pi') {
      // Pi model refs are "<provider_id>/<model_id>" strings passed to
      // `pi --model`; thinking levels map 1:1 onto Verde effort tags.
      options.push({
        label,
        value: row.model_id,
        ...(row.reasoning_supported !== false ? { efforts: CLAUDE_FULL_EFFORTS } : {}),
      })
    } else if (provider === 'grok') {
      // Grok Build reports its catalog over ACP; every model accepts a
      // reasoning effort (low..xhigh), and `max` is not offered.
      options.push({ label, value: row.model_id, efforts: GROK_EFFORTS })
    } else if (provider === 'antigravity') {
      // agy folds its thinking level into model ids; the daemon groups them
      // per base model and lists that model's tiers.
      const tiers = row.grok_effort_values?.length ? row.grok_effort_values : []
      options.push({
        label,
        value: row.model_id,
        ...(tiers.length ? { efforts: [DEFAULT_EFFORT, ...tiers.map((value) => ({ label: effortLabel(value), value }))] } : {}),
      })
    } else if (provider === 'fx') {
      // The daemon probes each fx model's reasoning tiers and Fast lane over
      // ACP; "Default" keeps fx's own tier.
      const tiers = row.reasoning_supported === false
        ? []
        : row.grok_effort_values?.length ? row.grok_effort_values : FX_EFFORT_VALUES
      options.push({
        label,
        value: row.model_id,
        ...(tiers.length ? { efforts: [DEFAULT_EFFORT, ...tiers.map((value) => ({ label: effortLabel(value), value }))] } : {}),
        ...(row.cursor_fast_supported ? { fast_supported: true } : {}),
      })
    } else if (provider === 'muse') {
      options.push({
        label,
        value: row.model_id,
        ...(row.description ? { description: row.description } : {}),
        efforts: row.model_id === 'muse-ember-1.0' ? MUSE_EMBER_EFFORTS : MUSE_EFFORTS,
      })
    } else {
      options.push({ label, value: row.model_id })
    }
  }
  return options
}

const DEFAULT_EFFORT: EffortOption = { label: 'Default', value: null }

/// CODEX_REASONING_OPTIONS for models through GPT-5.5.
const CODEX_EFFORTS: EffortOption[] = [
  DEFAULT_EFFORT,
  { label: 'Low', value: 'low' },
  { label: 'Medium', value: 'medium' },
  { label: 'High', value: 'high' },
  { label: 'Xhigh', value: 'xhigh' },
]

/// Current Codex models support max reasoning effort.
const CODEX_MAX_EFFORTS: EffortOption[] = [
  ...CODEX_EFFORTS,
  { label: 'Max', value: 'max' },
]

/// Codex models supporting ultra reasoning effort.
const CODEX_ULTRA_EFFORTS: EffortOption[] = [
  ...CODEX_MAX_EFFORTS,
  { label: 'Ultra', value: 'ultra' },
]

/// Flagship Codex models supporting persistent reasoning effort.
const CODEX_PERSISTENT_EFFORTS: EffortOption[] = [
  ...CODEX_ULTRA_EFFORTS,
  { label: 'Persistent', value: 'persistent' },
]

/// CLAUDE_FULL_EFFORT_VALUES for reasoning-capable Claude models.
const CLAUDE_FULL_EFFORTS: EffortOption[] = [
  DEFAULT_EFFORT,
  { label: 'Low', value: 'low' },
  { label: 'Medium', value: 'medium' },
  { label: 'High', value: 'high' },
  { label: 'Xhigh', value: 'xhigh' },
  { label: 'Max', value: 'max' },
]

const CODEX_MODELS: ModelOption[] = [
  {
    label: 'GPT-6.3 Astra',
    value: 'gpt-6.3-astra',
    description: 'Our most capable and intuitive model.',
    efforts: CODEX_PERSISTENT_EFFORTS,
  },
  { label: 'GPT-6.2 Sol', value: 'gpt-6.2-sol', efforts: CODEX_ULTRA_EFFORTS },
  { label: 'GPT-6.2 Astra', value: 'gpt-6.2-astra', efforts: CODEX_ULTRA_EFFORTS },
  { label: 'GPT-6.1 Terra', value: 'gpt-6.1-terra', efforts: CODEX_ULTRA_EFFORTS },
  { label: 'GPT-6.1 Sol', value: 'gpt-6.1-sol', efforts: CODEX_ULTRA_EFFORTS },
  { label: 'GPT-6 Astra', value: 'gpt-6-astra', efforts: CODEX_ULTRA_EFFORTS },
  { label: 'GPT-6 Sol', value: 'gpt-6-sol', efforts: CODEX_ULTRA_EFFORTS },
  { label: 'GPT-6 Luna', value: 'gpt-6-luna', efforts: CODEX_MAX_EFFORTS },
  { label: 'GPT-5.6 Sol', value: 'gpt-5.6-sol', efforts: CODEX_MAX_EFFORTS },
  { label: 'GPT-5.5', value: 'gpt-5.5', efforts: CODEX_EFFORTS },
  { label: 'GPT-5.6 Terra', value: 'gpt-5.6-terra', efforts: CODEX_MAX_EFFORTS },
  { label: 'GPT-5.6 Luna', value: 'gpt-5.6-luna', efforts: CODEX_MAX_EFFORTS },
]

const CLAUDE_MODELS: ModelOption[] = [
  // Verde's default is the `opus` alias; Claude Code's own `default` can run an older Opus.
  { label: 'Default (Opus 5.6)', value: 'opus', efforts: CLAUDE_FULL_EFFORTS },
  { label: 'Opus 5.6 (1M context)', value: 'opus[1m]', efforts: CLAUDE_FULL_EFFORTS },
  { label: 'Fable 5.2', value: 'claude-fable-5-2', efforts: CLAUDE_FULL_EFFORTS },
  { label: 'Fable 5.1', value: 'fable[1m]', efforts: CLAUDE_FULL_EFFORTS },
  { label: 'Sonnet 5.6', value: 'sonnet', efforts: CLAUDE_FULL_EFFORTS },
  { label: 'Haiku 5.5', value: 'haiku', efforts: CLAUDE_FULL_EFFORTS },
  { label: 'Opus 5.5', value: 'claude-opus-5-5', efforts: CLAUDE_FULL_EFFORTS },
  { label: 'Sonnet 5.5', value: 'claude-sonnet-5-5', efforts: CLAUDE_FULL_EFFORTS },
]

/// OpenCode reasoning variants are dynamic model metadata the desktop fetches
/// live; the static table has none, so the web picker offers models only.
const OPENCODE_MODELS: ModelOption[] = [
  { label: 'GPT-5.5', value: 'opencode/gpt-5.5' },
  { label: 'GPT-5.4', value: 'opencode/gpt-5.4' },
  { label: 'Claude Opus 4.7', value: 'opencode/claude-opus-4-7' },
  { label: 'Claude Opus 4.6', value: 'opencode/claude-opus-4-6' },
  { label: 'Claude Sonnet 4.5', value: 'opencode/claude-sonnet-4-5' },
  { label: 'Gemini 3.1 Pro', value: 'opencode/gemini-3.1-pro' },
]

/// Pi's static fallback mirrors PI_MODEL_OPTIONS: "default" defers to the
/// model configured in the user's pi settings.
const PI_MODELS: ModelOption[] = [
  { label: 'Default (pi config)', value: 'default', efforts: CLAUDE_FULL_EFFORTS },
]

/// FX_REASONING_OPTIONS: fx tiers that share Verde's names (fx's `ultra`
/// has no Verde equivalent). Unprobed rows offer all of them; the daemon
/// skips any the session's model does not support.
const FX_EFFORT_VALUES = ['low', 'medium', 'high', 'xhigh', 'max']

/// Mirror of the desktop FX_MODEL_OPTIONS fallback.
const FX_MODELS: ModelOption[] = [
  { label: 'Default (fx config)', value: 'default', efforts: CLAUDE_FULL_EFFORTS, fast_supported: true },
  { label: 'GPT-5.2', value: 'openai/gpt-5.2', efforts: CLAUDE_FULL_EFFORTS },
  { label: 'GPT-5.4 Mini', value: 'openai/gpt-5.4-mini', efforts: CLAUDE_FULL_EFFORTS },
  { label: 'GPT-5.1 Codex', value: 'openai/gpt-5.1-codex', efforts: CLAUDE_FULL_EFFORTS },
  { label: 'Claude Sonnet 5', value: 'anthropic/claude-sonnet-5', efforts: CLAUDE_FULL_EFFORTS },
]

/// GROK_REASONING_OPTIONS: grok efforts stop at xhigh.
const GROK_EFFORTS: EffortOption[] = [
  DEFAULT_EFFORT,
  { label: 'Low', value: 'low' },
  { label: 'Medium', value: 'medium' },
  { label: 'High', value: 'high' },
  { label: 'Extra high', value: 'xhigh' },
]

/// Mirror of the desktop ANTIGRAVITY_MODEL_OPTIONS fallback: base models plus
/// agy's thinking tiers as a separate effort menu.
const ANTIGRAVITY_EFFORTS: EffortOption[] = [
  DEFAULT_EFFORT,
  { label: 'Low', value: 'low' },
  { label: 'Medium', value: 'medium' },
  { label: 'High', value: 'high' },
]
const ANTIGRAVITY_MODELS: ModelOption[] = [
  { label: 'Default (agy config)', value: 'default', efforts: ANTIGRAVITY_EFFORTS },
  { label: 'Gemini 3.8 Flash', value: 'gemini-3.8-flash', efforts: ANTIGRAVITY_EFFORTS },
]

/// Grok's static fallback mirrors GROK_MODEL_OPTIONS: "default" defers to the
/// model persisted in the user's grok config.
const GROK_MODELS: ModelOption[] = [
  { label: 'Default (grok config)', value: 'default', efforts: GROK_EFFORTS },
  { label: 'Grok 4.7', value: 'grok-4.7', efforts: GROK_EFFORTS },
  { label: 'Grok 4.6', value: 'grok-4.6', efforts: GROK_EFFORTS },
  { label: 'Grok 4.5', value: 'grok-4.5', efforts: GROK_EFFORTS },
]

/// Muse's MSP tier `ultra` is persisted as Verde's existing `max` value; the
/// native transport converts it back to `ultra` on turn/start.
const MUSE_EFFORTS: EffortOption[] = [
  DEFAULT_EFFORT,
  { label: 'Low', value: 'low' },
  { label: 'Medium', value: 'medium' },
  { label: 'High', value: 'high' },
  { label: 'Xhigh', value: 'xhigh' },
  { label: 'Ultra', value: 'max' },
]

const MUSE_EMBER_EFFORTS: EffortOption[] = [
  DEFAULT_EFFORT,
  { label: 'Minimal', value: 'minimal' },
  ...MUSE_EFFORTS.slice(1, -1),
  { label: 'Max', value: 'max' },
]

const MUSE_CONTRIBUTOR_DESCRIPTION =
  'Your content, including inter-session messages, may be used for product improvement.'

const MUSE_MODELS: ModelOption[] = [
  { label: 'muse-wonder-1.0', value: 'muse-wonder-1.0', efforts: MUSE_EFFORTS },
  {
    label: 'muse-wonder-full-1.0',
    value: 'muse-wonder-full-1.0',
    description: 'Requires a Muse Code Power or Maximum subscription.',
    efforts: MUSE_EFFORTS,
  },
  { label: 'muse-ember-1.0', value: 'muse-ember-1.0', efforts: MUSE_EMBER_EFFORTS },
  { label: 'muse-spark-1.3', value: 'muse-spark-1.3', efforts: MUSE_EFFORTS },
  {
    label: 'muse-spark-1.3-contributor',
    value: 'muse-spark-1.3-contributor',
    description: MUSE_CONTRIBUTOR_DESCRIPTION,
    efforts: MUSE_EFFORTS,
  },
  { label: 'muse-spark-1.2', value: 'muse-spark-1.2', efforts: MUSE_EFFORTS },
  {
    label: 'muse-spark-1.2-contributor',
    value: 'muse-spark-1.2-contributor',
    description: MUSE_CONTRIBUTOR_DESCRIPTION,
    efforts: MUSE_EFFORTS,
  },
]

const CURSOR_GROK_VARIANTS = ['low', 'medium', 'high']
const CURSOR_GPT_FULL_VARIANTS = ['none', 'low', 'medium', 'high', 'xhigh', 'max']
const CURSOR_GPT_55_VARIANTS = ['none', 'low', 'medium', 'high', 'extra-high']
const CURSOR_GPT_54_VARIANTS = ['low', 'medium', 'high', 'xhigh']
const CURSOR_CLAUDE_VARIANTS = ['low', 'medium', 'high', 'xhigh', 'max']

/// Cursor reasoning is stored as a provider variant; Fast is exposed only on
/// the same model rows marked cursor_fast_supported by the desktop.
const CURSOR_MODELS: ModelOption[] = [
  { label: 'Auto', value: 'auto' },
  { label: 'Grok 4.7', value: 'grok-4.7-medium', variants: ['low', 'medium', 'high', 'xhigh'], fast_supported: true },
  { label: 'Composer 2.5', value: 'composer-2.5', fast_supported: true },
  { label: 'Cursor Grok 4.5', value: 'cursor-grok-4.5-high', variants: CURSOR_GROK_VARIANTS, fast_supported: true },
  { label: 'Opus 4.8 Thinking', value: 'claude-opus-4-8-thinking-high', variants: CURSOR_CLAUDE_VARIANTS, fast_supported: true },
  { label: 'GPT-5.6 Sol', value: 'gpt-5.6-sol-medium', variants: CURSOR_GPT_FULL_VARIANTS, fast_supported: true },
  { label: 'GPT-5.5', value: 'gpt-5.5-medium', variants: CURSOR_GPT_55_VARIANTS, fast_supported: true },
  { label: 'Fable 5 Thinking', value: 'claude-fable-5-thinking-high', variants: CURSOR_CLAUDE_VARIANTS },
  { label: 'Sonnet 5 Thinking', value: 'claude-sonnet-5-thinking-high', variants: CURSOR_CLAUDE_VARIANTS },
  { label: 'GPT-5.6 Terra', value: 'gpt-5.6-terra-medium', variants: CURSOR_GPT_FULL_VARIANTS, fast_supported: true },
  { label: 'GPT-5.6 Luna', value: 'gpt-5.6-luna-medium', variants: CURSOR_GPT_FULL_VARIANTS, fast_supported: true },
  { label: 'GPT-5.4', value: 'gpt-5.4-medium', variants: CURSOR_GPT_54_VARIANTS, fast_supported: true },
  { label: 'Gemini 3.1 Pro', value: 'gemini-3.1-pro' },
  { label: 'Gemini 3.5 Flash', value: 'gemini-3.5-flash' },
  { label: 'Kimi K3', value: 'kimi-k3' },
  { label: 'GLM 5.2', value: 'glm-5.2-high' },
]

export function modelOptionsFor(provider: string | null | undefined): ModelOption[] {
  switch (provider) {
    case 'codex':
      return CODEX_MODELS
    case 'claude':
      return CLAUDE_MODELS
    case 'opencode':
      return OPENCODE_MODELS
    case 'cursor':
      return CURSOR_MODELS
    case 'pi':
      return PI_MODELS
    case 'fx':
      return FX_MODELS
    case 'grok':
      return GROK_MODELS
    case 'antigravity':
      return ANTIGRAVITY_MODELS
    case 'muse':
      return MUSE_MODELS
    default:
      return []
  }
}

/// The row a stored model names. Verde stored Claude's default as `default`
/// before switching to `opus`; hosts run both the same.
export function modelRow(options: ModelOption[], provider: string | null | undefined, model: string | null | undefined): ModelOption | undefined {
  if (!model) return options[0]
  const ref = provider === 'claude' && model === 'default' ? 'opus' : model
  return options.find((option) => option.value === ref)
}

/// Starting settings of a new chat on `provider`, from the host's
/// `config.chat.new_chat_defaults`. They are stored on the chat, so the
/// composer names what the first message sends. A model missing from the live
/// list (null while unloaded) leaves the provider default.
export function newChatSettings(config: unknown, provider: string, live: ModelOption[] | null) {
  const rows = (config as { chat?: { new_chat_defaults?: unknown } } | null)?.chat?.new_chat_defaults
  const row = (Array.isArray(rows) ? rows : []).find((item) => item?.provider === provider)
  if (typeof row?.model !== 'string' || !row.model) return {}
  if (live && !modelRow(live, provider, row.model)) return {}
  const reasoning = typeof row.reasoning === 'string' && row.reasoning ? row.reasoning : null
  return {
    model_ref: row.model as string,
    ...(reasoning && provider === 'opencode' ? { reasoning_variant: reasoning } : {}),
    // Cursor and fx carry effort in ways the remembered value does not.
    ...(reasoning && !['opencode', 'cursor', 'fx', 'custom_acp'].includes(provider) ? { reasoning_effort: reasoning } : {}),
    ...(row.fast === true && provider === 'codex' ? { fast_mode: 'on' } : {}),
  }
}

/// Default access mode for a new or imported web chat from the host's
/// `config.chat.new_chat_access`. Providers that cannot ask (`pi`,
/// `custom_acp`) stay on full access, and older daemons without the field
/// keep full access.
export function newChatAccess(config: unknown, provider: string): 'supervised' | 'full_access' {
  if (provider === 'pi' || provider === 'custom_acp') return 'full_access'
  const configured = (config as { chat?: { new_chat_access?: unknown } } | null)?.chat?.new_chat_access
  return configured === 'supervised' ? 'supervised' : 'full_access'
}

/// Preserves an existing chat's access mode across sparse snapshots or partial
/// updates so a missing field never raises a Supervised chat to full access.
export function preservedChatAccess(
  explicit: string | null | undefined,
  threadAccess: string | null | undefined,
  paneAccess: string | null | undefined,
): 'supervised' | 'full_access' {
  for (const candidate of [explicit, threadAccess, paneAccess]) {
    if (candidate === 'supervised' || candidate === 'full_access') return candidate
  }
  return 'full_access'
}

export function modelSupportsFast(provider: string | null | undefined, option: ModelOption | undefined): boolean {
  return provider === 'codex' || ((provider === 'cursor' || provider === 'fx') && option?.fast_supported === true)
}

/// Effort menu for the current model within an option list; empty hides the chip.
export function effortOptionsIn(
  options: ModelOption[],
  model: string | null | undefined,
): EffortOption[] {
  if (options.length === 0) return []
  const selected = options.find((option) => option.value === model) ?? options[0]
  return selected.efforts ?? []
}

/// OpenCode variant keys for the current model; empty hides the variant chip.
export function variantOptionsIn(options: ModelOption[], model: string | null | undefined): string[] {
  if (options.length === 0) return []
  const selected = options.find((option) => option.value === model) ?? options[0]
  return selected.variants ?? []
}

/// Effort menu against the static tables (fallback when no daemon catalog).
export function effortOptionsFor(
  provider: string | null | undefined,
  model: string | null | undefined,
): EffortOption[] {
  return effortOptionsIn(modelOptionsFor(provider), model)
}

export function effortLabel(value: string | null | undefined): string {
  if (!value) return 'Default'
  if (value === 'minimal') return 'Minimal'
  if (value === 'ultra') return 'Ultra'
  if (value === 'persistent') return 'Persistent'
  const known = CLAUDE_FULL_EFFORTS.find((option) => option.value === value)
  return known?.label ?? value
}
