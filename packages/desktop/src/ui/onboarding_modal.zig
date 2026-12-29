//! First-run dialogs: "Connect an AI provider" (with its inline setup
//! terminal), "Make Verde work better with your agents" (MCP), and on macOS
//! "Let Verde open your project folders" (privacy prompts, asked while the
//! user is at the screen).
//!
//! One layout pass per dialog feeds the pointer hits, the Tab stops, and the
//! positioned selectable text lines, so clicking, keyboard focus, drawing,
//! highlighting, and copy cannot drift apart. `layout.zig` calls in at its
//! modal hooks; `main.zig` routes pointer input and cursors here first.

const std = @import("std");
const palette = @import("palette");
const runtime = @import("runtime.zig");
const theme = @import("theme.zig");
const text_measure = @import("text_measure.zig");
const text_edit = @import("text_edit.zig");
const context_menu = @import("context_menu.zig");
const terminal_panel = @import("terminal_panel.zig");

const provider_setup = runtime.provider_setup;
const Provider = runtime.Provider;
const Readiness = runtime.ProviderReadiness;
const Snapshot = runtime.ProviderReadinessSnapshot;
const Action = runtime.PaletteModalAction;
const MissingRequirement = @import("../state/provider_controller.zig").MissingRequirement;
const folder_access = @import("../state/folder_access.zig");

pub const QueueHit = *const fn (*runtime.AppState, palette.Rect, Action, usize) void;

/// Top four well-known AI providers shown first on "Which AI do you use?".
pub const PRIMARY_PROVIDERS = [_]Provider{ .claude, .codex, .antigravity, .cursor };
/// Additional providers revealed under "More".
pub const MORE_PROVIDERS = [_]Provider{ .opencode, .grok, .muse, .pi, .fx };
/// Every installable provider in onboarding display order.
pub const PROVIDERS = PRIMARY_PROVIDERS ++ MORE_PROVIDERS;

/// Secondary action indices routed through `.provider_onboarding_open_guide`.
const SUB_MORE_TOGGLE: usize = 0;
const SUB_DETAILS_TOGGLE: usize = 1;
const SUB_REOPEN_PAGE: usize = 2;
const SUB_SUBMIT_CODE: usize = 3;
const SUB_CODE_FIELD: usize = 4;
const SUB_COPY_USER_CODE: usize = 5;
const SUB_EXIT_ENGINE: usize = 6;
const SUB_REVEAL_CODE_FIELD: usize = 7;
const SUB_CHOICE_BASE: usize = 100;

/// Providers disabled in Settings are hidden from the model picker and new
/// chats, so the dialog leaves their rows out too.
fn rowShown(state: *runtime.AppState, provider: Provider) bool {
    return state.chatProviderEnabled(provider);
}

fn isMoreProvider(provider: Provider) bool {
    for (MORE_PROVIDERS) |item| {
        if (item == provider) return true;
    }
    return false;
}

fn anyMoreEnabled(state: *runtime.AppState) bool {
    for (MORE_PROVIDERS) |provider| {
        if (rowShown(state, provider)) return true;
    }
    return false;
}

fn moreExpanded(state: *runtime.AppState) bool {
    if (state.settings_controller.provider_setup.more_expanded) return true;
    if (state.settings_controller.provider_onboarding_highlight) |provider| {
        if (isMoreProvider(provider)) return true;
    }
    return false;
}

fn rowVisibleInList(state: *runtime.AppState, index: usize) bool {
    if (index >= PROVIDERS.len) return false;
    const provider = PROVIDERS[index];
    if (!rowShown(state, provider)) return false;
    if (isMoreProvider(provider) and !moreExpanded(state)) return false;
    return true;
}

fn shownPrimaryCount(state: *runtime.AppState) usize {
    var count: usize = 0;
    for (PRIMARY_PROVIDERS) |provider| {
        if (rowShown(state, provider)) count += 1;
    }
    return count;
}

fn shownRowCount(state: *runtime.AppState) usize {
    var count: usize = 0;
    for (PROVIDERS, 0..) |_, index| {
        if (rowVisibleInList(state, index)) count += 1;
    }
    return count;
}

/// Visual position of `PROVIDERS[index]` among the currently visible rows;
/// null when hidden or collapsed under "More".
fn rowSlot(state: *runtime.AppState, index: usize) ?usize {
    if (!rowVisibleInList(state, index)) return null;
    var slot: usize = 0;
    for (0..index) |i| {
        if (rowVisibleInList(state, i)) slot += 1;
    }
    return slot;
}

// ---- visibility ---------------------------------------------------------

fn providerVisible(state: *const runtime.AppState) bool {
    return state.settings_controller.provider_onboarding_visible;
}

fn mcpVisible(state: *const runtime.AppState) bool {
    return state.settings_controller.mcp_onboarding_visible and !state.settings_controller.provider_onboarding_visible;
}

/// The folder step waits behind the provider and MCP dialogs.
fn folderVisible(state: *const runtime.AppState) bool {
    const sc = &state.settings_controller;
    return sc.folder_access_onboarding_visible and !sc.provider_onboarding_visible and !sc.mcp_onboarding_visible;
}

/// Modals drawn above the onboarding dialogs (see `layout.renderRoot`).
fn coveredByHigherModal(state: *runtime.AppState) bool {
    return state.settings_controller.modal_visible or
        state.workspaceSettingsOpen() or
        state.runtime_connections.wizard_open or
        state.command_controller.open or
        state.folder_browser.open or
        state.custom_agent_form.open or
        state.runtimeCredentialModalOpen() or
        state.runtimeTrustProposal() != null;
}

/// True when an onboarding dialog is the topmost layer, so it owns keys,
/// pointer input, and the cursor.
pub fn onTop(state: *runtime.AppState) bool {
    return (providerVisible(state) or mcpVisible(state) or folderVisible(state)) and !coveredByHigherModal(state);
}

// ---- provider dialog geometry ------------------------------------------

const PAD_UI: f32 = 22.0;
const BUTTON_H_UI: f32 = 36.0;
const BUTTON_GAP_UI: f32 = 10.0;
const CLOSE_W_UI: f32 = 104.0;
const CHECK_W_UI: f32 = 126.0;
const BACK_W_UI: f32 = 104.0;
const ROW_H_UI: f32 = 58.0;
const ROW_GAP_UI: f32 = 8.0;
const MORE_ROW_H_UI: f32 = 34.0;
const ROW_RADIUS_UI: f32 = 9.0;
const TEXT_INSET_UI: f32 = 34.0;
const ACTION_W_UI: f32 = 88.0;
const ACTION_H_UI: f32 = 30.0;
const CHOICE_H_UI: f32 = 40.0;
const CHOICE_GAP_UI: f32 = 8.0;
const CODE_FIELD_H_UI: f32 = 36.0;
const PROGRESS_H_UI: f32 = 8.0;
const DETAILS_BOX_H_UI: f32 = 156.0;
/// Dialog text face: the prose-bold face v0.1.127 drew this dialog with (the
/// renderer's default for role-less text, as in the rest of the app's
/// modals). The `.ui` role is the Cal Sans display face, whose tight
/// tracking collapses spaces at these small sizes.
const TEXT_ROLE: palette.FontRole = .prose_bold;
/// Legacy setup terminal view: title line, up to two status lines, then terminal.
const SETUP_TERMINAL_TOP_UI: f32 = 62.0;

fn providerRect(width: f32, height: f32, expanded: bool) palette.Rect {
    const modal_w = theme.clampf(width * 0.48, theme.scaledUi(480.0), theme.scaledUi(620.0));
    const want_h = if (expanded) theme.scaledUi(580.0) else theme.scaledUi(476.0);
    const modal_h = theme.clampf(want_h, theme.scaledUi(400.0), @max(height - theme.scaledUi(36.0), theme.scaledUi(400.0)));
    return .{ .x = (width - modal_w) * 0.5, .y = (height - modal_h) * 0.5, .w = modal_w, .h = modal_h };
}

const ProviderLayout = struct {
    modal: palette.Rect,
    /// Visible band for the provider rows; rows scroll inside it.
    list: palette.Rect,
    row_h: f32,
    row_gap: f32,
    more_h: f32,
    primary_count: usize,
    has_more_toggle: bool,
    max_scroll_y: f32,
    button_y: f32,
    button_h: f32,
};

/// While the legacy setup terminal shows (Settings updates or remote machines),
/// the dialog grows to most of the window so terminal output is readable.
fn setupRect(width: f32, height: f32) palette.Rect {
    const margin = theme.scaledUi(16.0);
    const max_w = @max(width - margin * 2.0, 0.0);
    const max_h = @max(height - margin * 2.0, 0.0);
    const modal_w = @min(@max(width * 0.85, @min(theme.scaledUi(540.0), max_w)), max_w);
    const modal_h = @min(@max(height * 0.85, @min(theme.scaledUi(500.0), max_h)), max_h);
    return .{ .x = (width - modal_w) * 0.5, .y = (height - modal_h) * 0.5, .w = modal_w, .h = modal_h };
}

/// The provider dialog's layout for its list or legacy terminal setup view.
fn providerLayoutFor(state: *runtime.AppState, width: f32, height: f32) ProviderLayout {
    const row_count = shownRowCount(state);
    const primary_count = shownPrimaryCount(state);
    const expanded = moreExpanded(state);
    // "More" appears only while collapsed; once expanded the whole list shows
    // in one uninterrupted piece with no "Fewer" button in the middle.
    const has_more = anyMoreEnabled(state) and !expanded;
    if (state.settings_controller.provider_setup.dock != null and !state.settings_controller.provider_setup.engine_active) {
        return providerLayoutIn(setupRect(width, height), row_count, primary_count, false);
    }
    return providerLayoutIn(providerRect(width, height, expanded), row_count, primary_count, has_more);
}

fn providerLayout(width: f32, height: f32, row_count: usize) ProviderLayout {
    return providerLayoutIn(providerRect(width, height, row_count > PRIMARY_PROVIDERS.len), row_count, @min(row_count, PRIMARY_PROVIDERS.len), true);
}

fn providerLayoutIn(modal: palette.Rect, row_count: usize, primary_count: usize, has_more_toggle: bool) ProviderLayout {
    const pad = theme.scaledUi(PAD_UI);
    const button_h = theme.scaledUi(BUTTON_H_UI);
    const button_y = modal.y + modal.h - pad - button_h;
    const list_top = modal.y + pad + theme.scaledUi(34.0) + theme.scaledUi(30.0);
    const list_bottom = button_y - theme.scaledUi(14.0);
    const row_h = theme.scaledUi(ROW_H_UI);
    const row_gap = theme.scaledUi(ROW_GAP_UI);
    const more_h = if (has_more_toggle) theme.scaledUi(MORE_ROW_H_UI) else 0.0;
    const count: f32 = @floatFromInt(row_count);
    var content_h = if (row_count > 0) row_h * count + row_gap * (count - 1.0) else 0.0;
    if (has_more_toggle) {
        content_h += more_h + (if (row_count > 0) row_gap else 0.0);
    }
    const list: palette.Rect = .{ .x = modal.x + pad, .y = list_top, .w = modal.w - pad * 2.0, .h = @max(list_bottom - list_top, 0.0) };
    return .{
        .modal = modal,
        .list = list,
        .row_h = row_h,
        .row_gap = row_gap,
        .more_h = more_h,
        .primary_count = primary_count,
        .has_more_toggle = has_more_toggle,
        .max_scroll_y = @max(content_h - list.h, 0.0),
        .button_y = button_y,
        .button_h = button_h,
    };
}

/// Visual rect of the `slot`-th visible provider row. Rows after the primary
/// set sit below the "More" / "Fewer" toggle bar.
fn rowRect(layout: ProviderLayout, slot: usize, scroll_y: f32) palette.Rect {
    var y = layout.list.y - scroll_y + @as(f32, @floatFromInt(slot)) * (layout.row_h + layout.row_gap);
    if (layout.has_more_toggle and slot >= layout.primary_count) {
        y += layout.more_h + layout.row_gap;
    }
    return .{ .x = layout.list.x, .y = y, .w = layout.list.w, .h = layout.row_h };
}

fn moreToggleRect(layout: ProviderLayout, scroll_y: f32) palette.Rect {
    const y = layout.list.y - scroll_y + @as(f32, @floatFromInt(layout.primary_count)) * (layout.row_h + layout.row_gap);
    return .{ .x = layout.list.x, .y = y, .w = layout.list.w, .h = layout.more_h };
}

/// Geometry of the unified engine setup screen ("Setting up <name>").
const EngineSetupLayout = struct {
    modal: palette.Rect,
    title_y: f32,
    progress_bar: ?palette.Rect = null,
    status_y: f32,
    choices_top: f32 = 0.0,
    choice_count: usize = 0,
    user_code_card: ?palette.Rect = null,
    user_code_copy: ?palette.Rect = null,
    code_field: ?palette.Rect = null,
    code_submit: ?palette.Rect = null,
    reopen_btn: ?palette.Rect = null,
    have_code_btn: ?palette.Rect = null,
    details_box: ?palette.Rect = null,
    details_toggle: palette.Rect,
    secondary_btn: ?palette.Rect = null,
    primary_btn: ?palette.Rect = null,
};

const PASTE_CODE_HINT = "The page shows a code. Paste it here.";

fn expectsPastedCodeNow(snap: provider_setup.EngineSnapshot) bool {
    return snap.expects_pasted_code or snap.code_prompt == .always;
}

fn codeFieldVisible(snap: provider_setup.EngineSnapshot) bool {
    if (expectsPastedCodeNow(snap)) return true;
    return snap.code_prompt == .sometimes and code_field_revealed;
}

fn haveCodeButtonVisible(snap: provider_setup.EngineSnapshot) bool {
    return !expectsPastedCodeNow(snap) and snap.code_prompt == .sometimes and !code_field_revealed;
}
fn engineSetupLayout(state: *const runtime.AppState, width: f32, height: f32) EngineSetupLayout {
    const setup = &state.settings_controller.provider_setup;
    const snap = setup.engine_snapshot;
    const active = !provider_setup.isTerminalPhase(snap.phase);
    const pad = theme.scaledUi(PAD_UI);
    const modal_w = theme.clampf(width * 0.48, theme.scaledUi(480.0), theme.scaledUi(620.0));
    const content_w = modal_w - pad * 2.0;

    // Measure stacked height top-to-bottom so the card fits tightly without
    // dead space, then clamp to window height.
    var h: f32 = pad;
    h += theme.scaledUi(36.0); // Title
    const has_progress = active and snap.phase != .choosing;
    if (has_progress) h += theme.scaledUi(PROGRESS_H_UI) + theme.scaledUi(14.0);
    h += theme.scaledUi(44.0); // Status / error line (up to 2 wrapped lines)

    const choice_count: usize = if (snap.phase == .choosing) snap.choices.len else 0;
    const choice_h = theme.scaledUi(CHOICE_H_UI);
    const choice_gap = theme.scaledUi(CHOICE_GAP_UI);
    if (choice_count > 0) {
        h += theme.scaledUi(6.0);
        h += choice_h * @as(f32, @floatFromInt(choice_count)) + choice_gap * @as(f32, @floatFromInt(choice_count - 1));
        h += theme.scaledUi(12.0);
    }

    const has_user_code = active and snap.user_code != null;
    if (has_user_code) h += theme.scaledUi(48.0) + theme.scaledUi(12.0);

    const has_code_field = active and codeFieldVisible(snap);
    const has_have_code = active and haveCodeButtonVisible(snap);
    if (has_code_field) h += theme.scaledUi(CODE_FIELD_H_UI) + theme.scaledUi(12.0);

    const has_reopen = active and snap.can_reopen_page;
    const has_action_row = has_reopen or has_have_code;
    if (has_action_row) h += theme.scaledUi(ACTION_H_UI + 4.0) + theme.scaledUi(12.0);

    const has_details = setup.details_open;
    const details_h = theme.scaledUi(DETAILS_BOX_H_UI);
    if (has_details) h += details_h + theme.scaledUi(14.0);

    const button_h = theme.scaledUi(BUTTON_H_UI);
    h += theme.scaledUi(10.0) + button_h + pad;

    const max_h = @max(height - theme.scaledUi(36.0), theme.scaledUi(240.0));
    const modal_h = @min(h, max_h);
    const modal: palette.Rect = .{
        .x = (width - modal_w) * 0.5,
        .y = (height - modal_h) * 0.5,
        .w = modal_w,
        .h = modal_h,
    };

    var y = modal.y + pad;
    const title_y = y;
    y += theme.scaledUi(36.0);

    var out: EngineSetupLayout = .{
        .modal = modal,
        .title_y = title_y,
        .status_y = y,
        .details_toggle = .{},
    };

    if (has_progress) {
        out.progress_bar = .{ .x = modal.x + pad, .y = y, .w = content_w, .h = theme.scaledUi(PROGRESS_H_UI) };
        y += theme.scaledUi(PROGRESS_H_UI) + theme.scaledUi(14.0);
    }

    out.status_y = y;
    y += theme.scaledUi(44.0);

    if (choice_count > 0) {
        y += theme.scaledUi(6.0);
        out.choices_top = y;
        out.choice_count = choice_count;
        y += choice_h * @as(f32, @floatFromInt(choice_count)) + choice_gap * @as(f32, @floatFromInt(choice_count - 1)) + theme.scaledUi(12.0);
    }

    if (has_user_code) {
        const card_h = theme.scaledUi(48.0);
        const card: palette.Rect = .{ .x = modal.x + pad, .y = y, .w = content_w, .h = card_h };
        const copy_w = theme.scaledUi(104.0);
        const copy_h = theme.scaledUi(ACTION_H_UI);
        out.user_code_card = card;
        out.user_code_copy = .{ .x = card.x + card.w - copy_w - theme.scaledUi(10.0), .y = card.y + (card.h - copy_h) * 0.5, .w = copy_w, .h = copy_h };
        y += card_h + theme.scaledUi(12.0);
    }

    if (has_code_field) {
        const field_h = theme.scaledUi(CODE_FIELD_H_UI);
        const submit_w = theme.scaledUi(104.0);
        const gap = theme.scaledUi(8.0);
        out.code_field = .{ .x = modal.x + pad, .y = y, .w = @max(content_w - submit_w - gap, theme.scaledUi(120.0)), .h = field_h };
        out.code_submit = .{ .x = modal.x + pad + content_w - submit_w, .y = y, .w = submit_w, .h = field_h };
        y += field_h + theme.scaledUi(12.0);
    }

    if (has_action_row) {
        const row_h = theme.scaledUi(ACTION_H_UI + 4.0);
        var btn_x = modal.x + pad;
        if (has_reopen) {
            const reopen_w = theme.scaledUi(178.0);
            out.reopen_btn = .{ .x = btn_x, .y = y, .w = reopen_w, .h = row_h };
            btn_x += reopen_w + theme.scaledUi(10.0);
        }
        if (has_have_code) {
            const code_w = theme.scaledUi(126.0);
            out.have_code_btn = .{ .x = btn_x, .y = y, .w = code_w, .h = row_h };
        }
        y += row_h + theme.scaledUi(12.0);
    }

    const button_y = modal.y + modal.h - pad - button_h;
    if (has_details) {
        const avail_h = @max(button_y - theme.scaledUi(14.0) - y, theme.scaledUi(64.0));
        out.details_box = .{ .x = modal.x + pad, .y = y, .w = content_w, .h = @min(details_h, avail_h) };
    }

    const details_w = if (setup.details_open) theme.scaledUi(112.0) else theme.scaledUi(86.0);
    out.details_toggle = .{ .x = modal.x + pad, .y = button_y, .w = details_w, .h = button_h };

    const gap = theme.scaledUi(BUTTON_GAP_UI);
    const right = modal.x + modal.w - pad;
    if (active) {
        const cancel_w = theme.scaledUi(104.0);
        out.secondary_btn = .{ .x = right - cancel_w, .y = button_y, .w = cancel_w, .h = button_h };
    } else if (provider_setup.canRetryEngine(snap)) {
        const retry_w = theme.scaledUi(116.0);
        const back_w = theme.scaledUi(96.0);
        out.primary_btn = .{ .x = right - retry_w, .y = button_y, .w = retry_w, .h = button_h };
        out.secondary_btn = .{ .x = right - retry_w - gap - back_w, .y = button_y, .w = back_w, .h = button_h };
    } else {
        const back_w = theme.scaledUi(96.0);
        out.secondary_btn = .{ .x = right - back_w, .y = button_y, .w = back_w, .h = button_h };
    }

    return out;
}

fn engineChoiceRect(layout: EngineSetupLayout, index: usize) palette.Rect {
    const pad = theme.scaledUi(PAD_UI);
    const choice_h = theme.scaledUi(CHOICE_H_UI);
    const gap = theme.scaledUi(CHOICE_GAP_UI);
    return .{
        .x = layout.modal.x + pad,
        .y = layout.choices_top + @as(f32, @floatFromInt(index)) * (choice_h + gap),
        .w = layout.modal.w - pad * 2.0,
        .h = choice_h,
    };
}

const Footer = struct {
    close: palette.Rect,
    check: palette.Rect,
    /// Legacy setup view only. Right-aligned beside the primary button.
    back: palette.Rect,
};

fn providerFooter(layout: ProviderLayout) Footer {
    const pad = theme.scaledUi(PAD_UI);
    const gap = theme.scaledUi(BUTTON_GAP_UI);
    const check_w = theme.scaledUi(CHECK_W_UI);
    const check: palette.Rect = .{ .x = layout.modal.x + layout.modal.w - pad - check_w, .y = layout.button_y, .w = check_w, .h = layout.button_h };
    const back_w = theme.scaledUi(BACK_W_UI);
    return .{
        .close = .{ .x = layout.modal.x + pad, .y = layout.button_y, .w = theme.scaledUi(CLOSE_W_UI), .h = layout.button_h },
        .check = check,
        .back = .{ .x = check.x - gap - back_w, .y = layout.button_y, .w = back_w, .h = layout.button_h },
    };
}

/// Legacy setup-view footer: the primary sized to its label, the secondary
/// right beside it.
fn setupFooter(layout: ProviderLayout, primary_label: ?[]const u8) Footer {
    var footer = providerFooter(layout);
    const label = primary_label orelse {
        // No primary: the secondary takes its place at the right edge.
        footer.back.x = footer.check.x + footer.check.w - footer.back.w;
        footer.check.w = 0.0;
        return footer;
    };
    const want_w = text_measure.textWidth(TEXT_ROLE, theme.scaledUi(14.0), label) + theme.scaledUi(32.0);
    const right = footer.check.x + footer.check.w;
    const max_w = @max(right - layout.modal.x - theme.scaledUi(PAD_UI) - footer.back.w - theme.scaledUi(BUTTON_GAP_UI), theme.scaledUi(CHECK_W_UI));
    const check_w = theme.clampf(want_w, theme.scaledUi(CHECK_W_UI), max_w);
    footer.check.x = right - check_w;
    footer.check.w = check_w;
    footer.back.x = footer.check.x - theme.scaledUi(BUTTON_GAP_UI) - footer.back.w;
    return footer;
}

/// Label for the legacy setup view's primary action; null when it has none.
fn setupPrimaryLabel(state: *runtime.AppState, buf: []u8) ?[]const u8 {
    const setup = &state.settings_controller.provider_setup;
    return switch (provider_setup.primaryAction(state)) {
        .none => null,
        .done => "Done",
        .copy_code => "Copy code & open GitHub",
        .sign_in_next => std.fmt.bufPrint(buf, "Sign in to {s}", .{setup.subjectName()}) catch "Sign in",
        .check_again => if (state.settings_controller.provider_recheck_generation != 0 or setup.checking_until_ms != 0) "Checking..." else "Check again",
    };
}

fn setupSecondaryLabel(state: *runtime.AppState) []const u8 {
    return if (provider_setup.primaryAction(state) == .sign_in_next) "Not now" else "Back";
}

fn setupTerminalRect(layout: ProviderLayout) palette.Rect {
    const top = layout.list.y + theme.scaledUi(SETUP_TERMINAL_TOP_UI);
    return .{ .x = layout.list.x, .y = top, .w = layout.list.w, .h = @max(layout.list.y + layout.list.h - top, theme.scaledUi(80.0)) };
}

fn actionRect(row: palette.Rect) palette.Rect {
    const w = theme.scaledUi(ACTION_W_UI);
    const h = theme.scaledUi(ACTION_H_UI);
    return .{ .x = row.x + row.w - w - theme.scaledUi(12.0), .y = row.y + (row.h - h) * 0.5, .w = w, .h = h };
}

/// Row button label on "Which AI do you use?": one "Set up" button for every
/// provider that is supported on this system and not already ready.
fn rowActionLabel(state: *runtime.AppState, provider: Provider, readiness: Readiness) ?[]const u8 {
    if (readiness == .ready) return null;
    if (provider_setup.remoteRowState(state, provider) == .signed_in_this_session) return null;
    if (state.settings_controller.provider_setup.target_profile_id == null and !provider_setup.isSupportedOnCurrentSystem(provider)) return null;
    return "Set up";
}

/// Codex registers Verde's tools as auto-approved (providers/mcp.zig); the
/// MCP dialog says so when Codex is installed.
fn codexDetected(state: *runtime.AppState) bool {
    const snapshot = state.providerReadinessSnapshot();
    return snapshot.installedForProvider(.codex);
}

const MCP_CODEX_NOTE = "In Codex, Verde's tools are set to auto-approve (no prompt per call).";
/// Extra dialog height for the Codex line.
const MCP_CODEX_NOTE_H_UI: f32 = 20.0;

fn mcpRect(state: *runtime.AppState, width: f32, height: f32) palette.Rect {
    const extra = if (codexDetected(state)) theme.scaledUi(MCP_CODEX_NOTE_H_UI) else 0.0;
    const modal_w = theme.clampf(width * 0.5, theme.scaledUi(520.0), theme.scaledUi(680.0));
    const modal_h = theme.clampf(height * 0.56, theme.scaledUi(400.0), theme.scaledUi(440.0)) + extra;
    return .{ .x = (width - modal_w) * 0.5, .y = (height - modal_h) * 0.5, .w = modal_w, .h = modal_h };
}

const McpFooter = struct { not_now: palette.Rect, enable: palette.Rect };

fn mcpFooter(modal: palette.Rect) McpFooter {
    const pad = theme.scaledUi(PAD_UI);
    const button_h = theme.scaledUi(BUTTON_H_UI);
    const button_y = modal.y + modal.h - pad - button_h;
    const enable_w = theme.scaledUi(176.0);
    return .{
        .not_now = .{ .x = modal.x + pad, .y = button_y, .w = theme.scaledUi(104.0), .h = button_h },
        .enable = .{ .x = modal.x + modal.w - pad - enable_w, .y = button_y, .w = enable_w, .h = button_h },
    };
}

// ---- folder access dialog geometry ----------------------------------------

const FOLDER_ROW_H_UI: f32 = 54.0;
const FOLDER_ROW_GAP_UI: f32 = 8.0;
const FOLDER_ACTION_W_UI: f32 = 124.0;
const FOLDER_FDA_W_UI: f32 = 200.0;
/// Title plus a three-line description above the rows.
const FOLDER_ROWS_TOP_UI: f32 = 112.0;

fn folderRect(width: f32, height: f32) palette.Rect {
    const modal_w = theme.clampf(width * 0.5, theme.scaledUi(540.0), theme.scaledUi(680.0));
    const modal_h = theme.clampf(height * 0.62, theme.scaledUi(490.0), theme.scaledUi(520.0));
    return .{ .x = (width - modal_w) * 0.5, .y = (height - modal_h) * 0.5, .w = modal_w, .h = modal_h };
}

const FolderLayout = struct {
    modal: palette.Rect,
    /// Band holding the three folder rows (arrow keys move within it).
    rows: palette.Rect,
    note_y: f32,
    full_disk: palette.Rect,
    skip: palette.Rect,
    primary: palette.Rect,
};

fn folderLayout(modal: palette.Rect) FolderLayout {
    const pad = theme.scaledUi(PAD_UI);
    const row_h = theme.scaledUi(FOLDER_ROW_H_UI);
    const gap = theme.scaledUi(FOLDER_ROW_GAP_UI);
    const count: f32 = @floatFromInt(folder_access.FOLDERS.len);
    const rows: palette.Rect = .{ .x = modal.x + pad, .y = modal.y + pad + theme.scaledUi(FOLDER_ROWS_TOP_UI), .w = modal.w - pad * 2.0, .h = row_h * count + gap * (count - 1.0) };
    const note_y = rows.y + rows.h + theme.scaledUi(18.0);
    const button_h = theme.scaledUi(BUTTON_H_UI);
    const button_y = modal.y + modal.h - pad - button_h;
    const primary_w = theme.scaledUi(150.0);
    return .{
        .modal = modal,
        .rows = rows,
        .note_y = note_y,
        .full_disk = .{ .x = modal.x + pad, .y = note_y + theme.scaledUi(38.0), .w = theme.scaledUi(FOLDER_FDA_W_UI), .h = theme.scaledUi(ACTION_H_UI) },
        .skip = .{ .x = modal.x + pad, .y = button_y, .w = theme.scaledUi(104.0), .h = button_h },
        .primary = .{ .x = modal.x + modal.w - pad - primary_w, .y = button_y, .w = primary_w, .h = button_h },
    };
}

fn folderRowRect(layout: FolderLayout, index: usize) palette.Rect {
    const row_h = theme.scaledUi(FOLDER_ROW_H_UI);
    const gap = theme.scaledUi(FOLDER_ROW_GAP_UI);
    return .{ .x = layout.rows.x, .y = layout.rows.y + @as(f32, @floatFromInt(index)) * (row_h + gap), .w = layout.rows.w, .h = row_h };
}

fn folderActionRect(row: palette.Rect) palette.Rect {
    const w = theme.scaledUi(FOLDER_ACTION_W_UI);
    const h = theme.scaledUi(ACTION_H_UI);
    return .{ .x = row.x + row.w - theme.scaledUi(12.0) - w, .y = row.y + (row.h - h) * 0.5, .w = w, .h = h };
}

/// Row button: ask macOS, or (denied) open System Settings. Asked, found,
/// and missing folders need nothing.
fn folderActionLabel(status: folder_access.Status) ?[]const u8 {
    return switch (status) {
        .unknown => "Allow",
        .denied => "Open Settings",
        .checking, .granted, .missing => null,
    };
}

fn folderStatusText(status: folder_access.Status) []const u8 {
    return switch (status) {
        .unknown => "Not asked yet",
        .checking => "Waiting for your answer in the macOS prompt...",
        .granted => "Allowed",
        .denied => "Not allowed. Turn it on in System Settings > Files and Folders.",
        .missing => "This Mac has no such folder.",
    };
}

fn folderStatusColor(status: folder_access.Status) [4]f32 {
    return switch (status) {
        .granted => theme.success(),
        .denied => theme.COLOR_YELLOW,
        .unknown, .checking, .missing => theme.COLOR_TEXT_MUTED,
    };
}

fn folderPrimaryLabel() []const u8 {
    return if (folder_access.anyUnasked()) "Allow all" else "Done";
}

// ---- hits and Tab stops ---------------------------------------------------

/// The dialog box itself, from the last layout pass.
var active_modal: palette.Rect = .{};
var frame_w: f32 = 0.0;
var frame_h: f32 = 0.0;

fn noQueue(_: *runtime.AppState, _: palette.Rect, _: Action, _: usize) void {}

/// Registers pointer hits for whichever onboarding dialog is showing and
/// rebuilds its Tab order from the same pass.
pub fn registerHits(state: *runtime.AppState, width: f32, height: f32, queue_hit: QueueHit) void {
    layoutPass(state, width, height, queue_hit);
}

fn layoutPass(state: *runtime.AppState, width: f32, height: f32, queue_hit: QueueHit) void {
    focus_stop_count = 0;
    frame_w = width;
    frame_h = height;
    code_field_rect = .{};
    const setup = &state.settings_controller.provider_setup;
    if (setup.dock == null) terminal_panel.resetStandaloneInput();
    if (!setup.engine_active or (!expectsPastedCodeNow(setup.engine_snapshot) and setup.engine_snapshot.code_prompt == .never) or provider_setup.isTerminalPhase(setup.engine_snapshot.phase)) {
        wipeCodeField(state.allocator);
    }
    if (providerVisible(state)) {
        registerProviderHits(state, width, height, queue_hit);
    } else if (mcpVisible(state)) {
        registerMcpHits(state, width, height, queue_hit);
    } else if (folderVisible(state)) {
        registerFolderHits(state, width, height, queue_hit);
    } else {
        resetInput();
        return;
    }
    if (keyboard_focus != null and focusedStopIndex() == null) {
        keyboard_focus = null;
        focus_ring_visible = false;
    }
}

fn registerChromeHits(state: *runtime.AppState, width: f32, height: f32, modal: palette.Rect, dismissible: bool, queue_hit: QueueHit) void {
    queue_hit(state, .{ .x = 0.0, .y = 0.0, .w = width, .h = height }, if (dismissible) .modal_dismiss else .modal_block, 0);
    queue_hit(state, modal, .modal_block, 0);
}

fn registerEngineSetupHits(state: *runtime.AppState, width: f32, height: f32, queue_hit: QueueHit) void {
    const setup = &state.settings_controller.provider_setup;
    const snap = setup.engine_snapshot;
    const active = !provider_setup.isTerminalPhase(snap.phase);
    const layout = engineSetupLayout(state, width, height);
    active_modal = layout.modal;
    // Never dismiss by stray outside click while an install or sign-in runs.
    registerChromeHits(state, width, height, layout.modal, !active, queue_hit);

    if (layout.choice_count > 0) {
        for (0..layout.choice_count) |index| {
            const rect = engineChoiceRect(layout, index);
            queue_hit(state, rect, .provider_onboarding_open_guide, SUB_CHOICE_BASE + index);
            recordStop(.provider_onboarding_open_guide, SUB_CHOICE_BASE + index, rect, layout.modal);
        }
    }
    if (layout.user_code_copy) |rect| {
        queue_hit(state, rect, .provider_onboarding_open_guide, SUB_COPY_USER_CODE);
        recordStop(.provider_onboarding_open_guide, SUB_COPY_USER_CODE, rect, null);
    }
    if (active and expectsPastedCodeNow(snap)) {
        if (!code_field_auto_focused) {
            code_field_auto_focused = true;
            code_field_focused = true;
        }
    } else {
        code_field_auto_focused = false;
        if (!active or !codeFieldVisible(snap)) code_field_focused = false;
    }

    if (layout.code_field) |rect| {
        code_field_rect = rect;
        queue_hit(state, rect, .provider_onboarding_open_guide, SUB_CODE_FIELD);
        recordStop(.provider_onboarding_open_guide, SUB_CODE_FIELD, rect, null);
    }
    if (layout.code_submit) |rect| {
        queue_hit(state, rect, .provider_onboarding_open_guide, SUB_SUBMIT_CODE);
        recordStop(.provider_onboarding_open_guide, SUB_SUBMIT_CODE, rect, null);
    }
    if (layout.reopen_btn) |rect| {
        queue_hit(state, rect, .provider_onboarding_open_guide, SUB_REOPEN_PAGE);
        recordStop(.provider_onboarding_open_guide, SUB_REOPEN_PAGE, rect, null);
    }
    if (layout.have_code_btn) |rect| {
        queue_hit(state, rect, .provider_onboarding_open_guide, SUB_REVEAL_CODE_FIELD);
        recordStop(.provider_onboarding_open_guide, SUB_REVEAL_CODE_FIELD, rect, null);
    }

    queue_hit(state, layout.details_toggle, .provider_onboarding_open_guide, SUB_DETAILS_TOGGLE);
    recordStop(.provider_onboarding_open_guide, SUB_DETAILS_TOGGLE, layout.details_toggle, null);

    if (layout.secondary_btn) |rect| {
        if (active) {
            queue_hit(state, rect, .provider_setup_back, 0);
            recordStop(.provider_setup_back, 0, rect, null);
        } else {
            queue_hit(state, rect, .provider_onboarding_open_guide, SUB_EXIT_ENGINE);
            recordStop(.provider_onboarding_open_guide, SUB_EXIT_ENGINE, rect, null);
        }
    }
    if (layout.primary_btn) |rect| {
        queue_hit(state, rect, .provider_onboarding_recheck, 0);
        recordStop(.provider_onboarding_recheck, 0, rect, null);
    }
}

fn registerProviderHits(state: *runtime.AppState, width: f32, height: f32, queue_hit: QueueHit) void {
    const sc = &state.settings_controller;
    const setup = &sc.provider_setup;
    if (setup.engine_active) {
        registerEngineSetupHits(state, width, height, queue_hit);
        return;
    }
    const layout = providerLayoutFor(state, width, height);
    active_modal = layout.modal;
    // Clicking outside closes the dialog, except while a legacy terminal
    // command runs, where a stray click would kill the login midway.
    const running = setup.dock != null and setup.status == .running;
    registerChromeHits(state, width, height, layout.modal, !running, queue_hit);
    const footer = providerFooter(layout);
    if (setup.dock != null) {
        var label_buf: [96]u8 = undefined;
        const setup_footer = setupFooter(layout, setupPrimaryLabel(state, &label_buf));
        queue_hit(state, setup_footer.back, .provider_setup_back, 0);
        if (setup_footer.check.w > 0.0) queue_hit(state, setup_footer.check, .provider_onboarding_recheck, 0);
        // While the command runs, keys (Tab included) belong to it.
        if (!running) {
            recordStop(.provider_setup_back, 0, setup_footer.back, null);
            if (setup_footer.check.w > 0.0) recordStop(.provider_onboarding_recheck, 0, setup_footer.check, null);
        }
        return;
    }
    scrollToHighlight(state, layout);
    const scroll_y = theme.clampf(sc.provider_onboarding_scroll_y, 0.0, layout.max_scroll_y);
    sc.provider_onboarding_scroll_y = scroll_y;
    sc.provider_onboarding_max_scroll_y = layout.max_scroll_y;
    const snapshot = provider_setup.readinessSnapshot(state);
    queue_hit(state, footer.close, .provider_onboarding_close, 0);

    // Visual order: primary rows, "More"/"Fewer" toggle, secondary rows (when expanded), then "Not now".
    for (0..PRIMARY_PROVIDERS.len) |index| {
        const slot = rowSlot(state, index) orelse continue;
        const provider = PROVIDERS[index];
        const row = rowRect(layout, slot, scroll_y);
        if (rowActionLabel(state, provider, snapshot.forProvider(provider)) != null) {
            const action = actionRect(row);
            const visible = rectIntersection(action, layout.list);
            if (visible.h > 0.0) queue_hit(state, visible, .provider_onboarding_action, index);
            recordStop(.provider_onboarding_action, index, action, layout.list);
        }
    }
    if (layout.has_more_toggle) {
        const toggle = moreToggleRect(layout, scroll_y);
        const visible = rectIntersection(toggle, layout.list);
        if (visible.h > 0.0) queue_hit(state, visible, .provider_onboarding_open_guide, SUB_MORE_TOGGLE);
        recordStop(.provider_onboarding_open_guide, SUB_MORE_TOGGLE, toggle, layout.list);
    }
    for (PRIMARY_PROVIDERS.len..PROVIDERS.len) |index| {
        const slot = rowSlot(state, index) orelse continue;
        const provider = PROVIDERS[index];
        const row = rowRect(layout, slot, scroll_y);
        if (rowActionLabel(state, provider, snapshot.forProvider(provider)) != null) {
            const action = actionRect(row);
            const visible = rectIntersection(action, layout.list);
            if (visible.h > 0.0) queue_hit(state, visible, .provider_onboarding_action, index);
            recordStop(.provider_onboarding_action, index, action, layout.list);
        }
    }
    recordStop(.provider_onboarding_close, 0, footer.close, null);
}

fn registerMcpHits(state: *runtime.AppState, width: f32, height: f32, queue_hit: QueueHit) void {
    const modal = mcpRect(state, width, height);
    active_modal = modal;
    registerChromeHits(state, width, height, modal, false, queue_hit);
    const footer = mcpFooter(modal);
    queue_hit(state, footer.not_now, .mcp_onboarding_not_now, 0);
    queue_hit(state, footer.enable, .mcp_onboarding_enable, 0);
    recordStop(.mcp_onboarding_not_now, 0, footer.not_now, null);
    recordStop(.mcp_onboarding_enable, 0, footer.enable, null);
}

fn registerFolderHits(state: *runtime.AppState, width: f32, height: f32, queue_hit: QueueHit) void {
    const layout = folderLayout(folderRect(width, height));
    active_modal = layout.modal;
    registerChromeHits(state, width, height, layout.modal, false, queue_hit);
    // Visual order: rows top to bottom, Full Disk Access, then the footer.
    for (folder_access.FOLDERS, 0..) |folder, index| {
        if (folderActionLabel(folder_access.status(folder)) == null) continue;
        const action = folderActionRect(folderRowRect(layout, index));
        queue_hit(state, action, .folder_access_row, index);
        // The row band as clip marks these as a list for Up/Down.
        recordStop(.folder_access_row, index, action, layout.rows);
    }
    queue_hit(state, layout.full_disk, .folder_access_full_disk, 0);
    queue_hit(state, layout.skip, .folder_access_skip, 0);
    queue_hit(state, layout.primary, .folder_access_primary, 0);
    recordStop(.folder_access_full_disk, 0, layout.full_disk, null);
    recordStop(.folder_access_skip, 0, layout.skip, null);
    recordStop(.folder_access_primary, 0, layout.primary, null);
}

/// One-shot scroll that brings the highlighted row (a model picked from an
/// unconnected provider, or a Settings action) into view, and moves focus
/// to its Install / Sign in without showing the ring.
fn scrollToHighlight(state: *runtime.AppState, layout: ProviderLayout) void {
    const sc = &state.settings_controller;
    if (!sc.provider_onboarding_scroll_to_highlight) return;
    sc.provider_onboarding_scroll_to_highlight = false;
    const provider = sc.provider_onboarding_highlight orelse return;
    const index = std.mem.indexOfScalar(Provider, &PROVIDERS, provider) orelse return;
    const slot = rowSlot(state, index) orelse return;
    const top = @as(f32, @floatFromInt(slot)) * (layout.row_h + layout.row_gap);
    sc.provider_onboarding_scroll_y = theme.clampf(top - (layout.list.h - layout.row_h) * 0.5, 0.0, layout.max_scroll_y);
    keyboard_focus = .{ .action = .provider_onboarding_action, .index = index };
    focus_ring_visible = false;
}

/// Actions the onboarding dialogs register; `layout.zig` routes their
/// clicks to `clickHit`.
pub fn ownsAction(action: Action) bool {
    return switch (action) {
        .mcp_onboarding_not_now,
        .mcp_onboarding_enable,
        .folder_access_skip,
        .folder_access_primary,
        .folder_access_row,
        .folder_access_full_disk,
        .provider_onboarding_close,
        .provider_onboarding_recheck,
        .provider_onboarding_open_guide,
        .provider_onboarding_action,
        .provider_onboarding_copy,
        .provider_setup_back,
        => true,
        else => false,
    };
}

/// A click on one of this dialog's controls: focus moves there without the
/// ring, then the control runs.
pub fn clickHit(state: *runtime.AppState, action: Action, index: usize) void {
    focus_ring_visible = false;
    if (stopIndexFor(action, index) != null) keyboard_focus = .{ .action = action, .index = index };
    closeTextMenu();
    activate(state, action, index);
}

fn activate(state: *runtime.AppState, action: Action, index: usize) void {
    const setup = &state.settings_controller.provider_setup;
    switch (action) {
        .mcp_onboarding_not_now => state.completeMcpOnboarding(false),
        .mcp_onboarding_enable => state.completeMcpOnboarding(true),
        .folder_access_skip => state.completeFolderAccessOnboarding(),
        .folder_access_primary => activatePrimary(state),
        .folder_access_row => if (index < folder_access.FOLDERS.len) {
            const folder = folder_access.FOLDERS[index];
            switch (folder_access.status(folder)) {
                .unknown => state.requestFolderAccess(folder),
                .denied => state.openPrivacySettings(false),
                else => {},
            }
        },
        .folder_access_full_disk => state.openPrivacySettings(true),
        .provider_onboarding_close => state.dismissProviderOnboarding(),
        .provider_onboarding_recheck => if (setup.engine_active) {
            if (provider_setup.canRetryEngine(setup.engine_snapshot)) {
                wipeCodeField(state.allocator);
                provider_setup.retryEngine(state);
            }
        } else if (setup.dock != null) switch (provider_setup.primaryAction(state)) {
            .none => {},
            .done => provider_setup.finishFlow(state),
            .sign_in_next => provider_setup.signInNext(state),
            .copy_code => provider_setup.copyCodeAndOpenGithub(state),
            .check_again => {
                provider_setup.refreshGithubProbe(state);
                state.recheckProviderReadiness();
            },
        },
        .provider_onboarding_open_guide => switch (index) {
            SUB_MORE_TOGGLE => {
                setup.more_expanded = !setup.more_expanded;
            },
            SUB_DETAILS_TOGGLE => {
                details_scroll_y = 0.0;
                provider_setup.toggleDetails(state);
            },
            SUB_REOPEN_PAGE => provider_setup.reopenEnginePage(state),
            SUB_SUBMIT_CODE => submitPastedCode(state),
            SUB_CODE_FIELD => {
                code_field_focused = true;
            },
            SUB_COPY_USER_CODE => provider_setup.copyEngineUserCode(state),
            SUB_EXIT_ENGINE => {
                wipeCodeField(state.allocator);
                provider_setup.exitEngineView(state);
            },
            SUB_REVEAL_CODE_FIELD => {
                code_field_revealed = true;
                code_field_focused = true;
                keyboard_focus = .{ .action = .provider_onboarding_open_guide, .index = SUB_CODE_FIELD };
            },
            else => if (index >= SUB_CHOICE_BASE and setup.engine_active) {
                const choice_index = index - SUB_CHOICE_BASE;
                if (choice_index < setup.engine_snapshot.choices.len) {
                    provider_setup.chooseEngineOption(state, setup.engine_snapshot.choices[choice_index].id);
                }
            },
        },
        .provider_onboarding_action => if (index < PROVIDERS.len) {
            wipeCodeField(state.allocator);
            provider_setup.start(state, PROVIDERS[index]);
        },
        .provider_onboarding_copy => if (index < PROVIDERS.len) provider_setup.copyCommand(state, PROVIDERS[index]),
        .provider_setup_back => {
            wipeCodeField(state.allocator);
            provider_setup.back(state);
        },
        else => {},
    }
    state.markDirty();
}

fn submitPastedCode(state: *runtime.AppState) void {
    const trimmed = std.mem.trim(u8, code_field.value(), &std.ascii.whitespace);
    if (trimmed.len == 0) return;
    provider_setup.submitEngineCode(state, trimmed);
    wipeCodeField(state.allocator);
}

/// The folder dialog's primary button (and Enter with nothing focused):
/// ask for every unasked folder, or close once all were answered.
pub fn activatePrimary(state: *runtime.AppState) void {
    if (folder_access.anyUnasked()) {
        state.requestFolderAccess(null);
    } else {
        state.completeFolderAccessOnboarding();
    }
    state.markDirty();
}

// ---- keyboard focus ---------------------------------------------------------
//
// Same model as the settings modal: stops are rebuilt by every layout pass in
// visual order (row Copy and Install / Sign in, then the footer), tracked by
// identity, and the ring shows only after keyboard input.

const FocusStop = struct {
    action: Action,
    index: usize,
    /// Unclipped, so focus can scroll a row into view.
    rect: palette.Rect,
    /// The scrolling list band for row controls; null for the footer.
    clip: ?palette.Rect,
};

const FocusRef = struct { action: Action, index: usize };

const MAX_FOCUS_STOPS: usize = PROVIDERS.len * 2 + 16;

var focus_stops: [MAX_FOCUS_STOPS]FocusStop = undefined;
var focus_stop_count: usize = 0;
var keyboard_focus: ?FocusRef = null;
var focus_ring_visible: bool = false;

/// Single-line input used only when the setup engine requests a pasted code.
/// Hidden behind "I have a code" until revealed (unless always required).
/// Wiped with `secureZero` on submit, cancel, or leaving the screen.
var code_field: text_edit.Field = .{ .max_bytes = 512 };
var code_field_revealed: bool = false;
var code_field_auto_focused: bool = false;
var code_field_focused: bool = false;
var code_field_dragging: bool = false;
var code_field_rect: palette.Rect = .{};
var code_field_text_x: f32 = 0.0;
var details_scroll_y: f32 = 0.0;
var details_max_scroll_y: f32 = 0.0;
var last_details_rect: ?palette.Rect = null;

/// True when the sign-in pasted-code field is active and focused, so the host
/// window should keep platform text input enabled.
pub fn wantsTextInput(state: *const runtime.AppState) bool {
    const setup = &state.settings_controller.provider_setup;
    return providerVisible(state) and
        setup.engine_active and
        codeFieldVisible(setup.engine_snapshot) and
        !provider_setup.isTerminalPhase(setup.engine_snapshot.phase) and
        code_field_focused;
}

fn wipeCodeField(allocator: std.mem.Allocator) void {
    if (code_field.text.items.len > 0) {
        std.crypto.secureZero(u8, code_field.text.items);
    }
    code_field.deinit(allocator);
    code_field_revealed = false;
    code_field_auto_focused = false;
    code_field_focused = false;
    code_field_dragging = false;
}

fn clearCodeFieldNoFree() void {
    if (code_field.text.items.len > 0) {
        std.crypto.secureZero(u8, code_field.text.items);
    }
    code_field.clear();
    code_field_revealed = false;
    code_field_auto_focused = false;
    code_field_focused = false;
    code_field_dragging = false;
}

fn codeFieldMeasurePrefix(font: f32, text: []const u8, end: usize) f32 {
    return text_measure.textPrefixWidth(.mono, text, font, end);
}

fn codeFieldOffsetAtX(x: f32) usize {
    const font = theme.scaledUi(13.5);
    return text_edit.offsetAtX(code_field.value(), x - code_field_text_x, font, codeFieldMeasurePrefix);
}

fn recordStop(action: Action, index: usize, rect: palette.Rect, clip: ?palette.Rect) void {
    if (focus_stop_count >= MAX_FOCUS_STOPS) return;
    focus_stops[focus_stop_count] = .{ .action = action, .index = index, .rect = rect, .clip = clip };
    focus_stop_count += 1;
}

fn stopIndexFor(action: Action, index: usize) ?usize {
    for (focus_stops[0..focus_stop_count], 0..) |stop, i| {
        if (stop.action == action and stop.index == index) return i;
    }
    return null;
}

fn focusedStopIndex() ?usize {
    const focus = keyboard_focus orelse return null;
    return stopIndexFor(focus.action, focus.index);
}

fn setFocus(state: *runtime.AppState, stop_index: usize) void {
    const stop = focus_stops[stop_index];
    keyboard_focus = .{ .action = stop.action, .index = stop.index };
    focus_ring_visible = true;
    code_field_focused = stop.action == .provider_onboarding_open_guide and stop.index == SUB_CODE_FIELD;
    if (stop.clip) |clip| {
        // Scroll just enough to reveal the control plus a small margin.
        const sc = &state.settings_controller;
        if (!sc.provider_setup.visible()) {
            const margin = theme.scaledUi(12.0);
            if (stop.rect.y < clip.y) {
                sc.provider_onboarding_scroll_y = @max(0.0, sc.provider_onboarding_scroll_y - (clip.y - stop.rect.y + margin));
            } else if (stop.rect.y + stop.rect.h > clip.y + clip.h) {
                sc.provider_onboarding_scroll_y = @min(sc.provider_onboarding_max_scroll_y, sc.provider_onboarding_scroll_y + stop.rect.y + stop.rect.h - (clip.y + clip.h) + margin);
            }
        }
    }
    state.markDirty();
}

/// Tab / Shift+Tab, wrapping at either end.
fn moveFocus(state: *runtime.AppState, forward: bool) void {
    const n = focus_stop_count;
    if (n == 0) return;
    const current = focusedStopIndex() orelse {
        setFocus(state, if (forward) 0 else n - 1);
        return;
    };
    setFocus(state, if (forward) (current + 1) % n else (current + n - 1) % n);
}

/// Up/Down move between provider rows, keeping the same control (Copy or
/// Install / Sign in) when the next row has it.
fn moveFocusRow(state: *runtime.AppState, current: usize, forward: bool) void {
    const row = focus_stops[current].index;
    var i = current;
    var target_row: ?usize = null;
    var fallback: ?usize = null;
    while (if (forward) i + 1 < focus_stop_count else i > 0) {
        i = if (forward) i + 1 else i - 1;
        const stop = focus_stops[i];
        if (stop.clip == null) break;
        if (stop.index == row) continue;
        if (target_row == null) target_row = stop.index;
        if (stop.index != target_row.?) break;
        if (fallback == null or !forward) fallback = i;
        if (stop.action == focus_stops[current].action) {
            setFocus(state, i);
            return;
        }
    }
    if (fallback) |index| setFocus(state, index);
}

fn handleFocusKeyDown(state: *runtime.AppState, event: *const palette.event.KeyEvent) bool {
    const current = focusedStopIndex();
    switch (event.key) {
        .@"return", .kp_enter, .space => {
            if (current) |index| {
                focus_ring_visible = true;
                const stop = focus_stops[index];
                activate(state, stop.action, stop.index);
                return true;
            }
            if (event.key == .space) return false;
            // Nothing focused: Enter runs the dialog's primary action when one exists.
            if (providerVisible(state)) {
                const setup = &state.settings_controller.provider_setup;
                if (setup.engine_active) {
                    if (provider_setup.canRetryEngine(setup.engine_snapshot)) {
                        activate(state, .provider_onboarding_recheck, 0);
                    } else if (provider_setup.isTerminalPhase(setup.engine_snapshot.phase)) {
                        activate(state, .provider_onboarding_open_guide, SUB_EXIT_ENGINE);
                    }
                } else if (setup.dock != null) {
                    activate(state, .provider_onboarding_recheck, 0);
                }
            } else if (mcpVisible(state)) {
                state.completeMcpOnboarding(true);
            } else {
                activatePrimary(state);
            }
            return true;
        },
        .up, .down => {
            const index = current orelse return false;
            if (focus_stops[index].clip == null) return false;
            moveFocusRow(state, index, event.key == .down);
            return true;
        },
        .left, .right => {
            const index = current orelse return false;
            const next = if (event.key == .right) index + 1 else index -% 1;
            if (next < focus_stop_count) setFocus(state, next);
            return true;
        },
        else => return false,
    }
}

// Arrow/Page/Home/End/Space scroll the provider list when no row control
// has focus, bounded by the max scroll from the last layout pass.
fn handleScrollKeyDown(state: *runtime.AppState, event: *const palette.event.KeyEvent) bool {
    const step = theme.scaledUi(48.0);
    const page = theme.scaledUi(240.0);
    const sc = &state.settings_controller;
    const delta: f32 = switch (event.key) {
        .down => step,
        .up => -step,
        .pagedown, .space => page,
        .pageup => -page,
        .end => sc.provider_onboarding_max_scroll_y,
        .home => -sc.provider_onboarding_scroll_y,
        else => return false,
    };
    sc.provider_onboarding_scroll_y = theme.clampf(sc.provider_onboarding_scroll_y + delta, 0.0, sc.provider_onboarding_max_scroll_y);
    state.markDirty();
    return true;
}

/// Keys for the topmost onboarding dialog. While a legacy setup terminal runs
/// its terminal gets them; while the pasted-code field is focused it owns
/// editing keys; otherwise dialog keyboard navigation owns every key.
pub fn handleKeyDown(state: *runtime.AppState, event: *const palette.event.KeyEvent) bool {
    if (!onTop(state)) return false;
    const setup = &state.settings_controller.provider_setup;
    const primary = event.mod.primary();
    // Dialog text selection outranks the terminal: Ctrl+C must copy it.
    if (primary and event.key == .c and selectionRange() != null and !code_field_focused) {
        copySelection(state);
        return true;
    }
    if (providerVisible(state) and setup.dock != null and !setup.engine_active and setup.status == .running) {
        return provider_setup.handleKeyDown(state, state.command_controller.keyboard_config, event);
    }
    if (wantsTextInput(state)) {
        if (event.key == .tab) {
            if (keyboard_focus == null) {
                keyboard_focus = .{ .action = .provider_onboarding_open_guide, .index = SUB_CODE_FIELD };
            }
            code_field_focused = false;
            closeTextMenu();
            moveFocus(state, !event.mod.shift);
            return true;
        }
        const result = code_field.handleKeyWithClipboard(state, event.key, event.mod) catch .unhandled;
        switch (result) {
            .changed, .moved => {
                state.markDirty();
                return true;
            },
            .submit => {
                submitPastedCode(state);
                state.markDirty();
                return true;
            },
            .cancel => {
                code_field_focused = false;
                state.markDirty();
                return true;
            },
            .unhandled => return true,
        }
    }
    if (primary) {
        if (event.key == .a and text_surface_clicked) selectAllText(state);
        return true;
    }
    switch (event.key) {
        .escape => {
            if (text_menu != null) {
                closeTextMenu();
            } else if (selectionRange() != null) {
                clearTextSelection();
            } else if (providerVisible(state) and setup.visible()) {
                wipeCodeField(state.allocator);
                provider_setup.back(state);
            } else if (providerVisible(state)) {
                state.dismissProviderOnboarding();
            } else if (mcpVisible(state)) {
                state.completeMcpOnboarding(false);
            } else {
                state.completeFolderAccessOnboarding();
            }
            state.markDirty();
            return true;
        },
        .tab => {
            closeTextMenu();
            moveFocus(state, !event.mod.shift);
            return true;
        },
        else => {},
    }
    if (handleFocusKeyDown(state, event)) return true;
    if (providerVisible(state) and !setup.visible()) _ = handleScrollKeyDown(state, event);
    return true;
}

/// Text typed while a dialog is on top: routed to the pasted-code field or
/// running legacy terminal; otherwise swallowed.
pub fn handleTextInput(state: *runtime.AppState, text: []const u8) bool {
    if (!onTop(state)) return false;
    if (wantsTextInput(state)) {
        if (code_field.insert(state.allocator, text) catch false) state.markDirty();
        return true;
    }
    const setup = &state.settings_controller.provider_setup;
    if (providerVisible(state) and setup.dock != null and !setup.engine_active) {
        return provider_setup.handleTextInput(state, text);
    }
    return true;
}

// Focus ring: accent outline offset outside the focused control, clipped to
// the list band for row controls.
fn drawFocusRing(state: *runtime.AppState) void {
    if (!focus_ring_visible) return;
    const index = focusedStopIndex() orelse return;
    const stop = focus_stops[index];
    const ring_w = crispStroke(2.0);
    const gap = ring_w;
    const ring = snapRect(.{ .x = stop.rect.x - gap, .y = stop.rect.y - gap, .w = stop.rect.w + gap * 2.0, .h = stop.rect.h + gap * 2.0 });
    // An accent ring around an accent-filled button reads as part of its
    // fill; those get a white ring instead.
    const color = paletteColor(if (stopIsAccentFilled(state, stop)) theme.COLOR_WHITE else theme.accent());
    const radius = theme.scaledUi(7.0) + gap;
    if (stop.clip) |clip| {
        state.palette_overlay_batch.rectBorderClipped(state.allocator, ring, color, radius, ring_w, clip) catch {};
    } else {
        state.palette_overlay_batch.rectBorder(state.allocator, ring, color, radius, ring_w) catch {};
    }
}

/// True for the buttons `drawButton` fills with the accent.
fn stopIsAccentFilled(state: *runtime.AppState, stop: FocusStop) bool {
    return switch (stop.action) {
        .provider_onboarding_recheck, .mcp_onboarding_enable, .folder_access_primary => true,
        .provider_onboarding_open_guide => stop.index == SUB_SUBMIT_CODE,
        .folder_access_row => stop.index < folder_access.FOLDERS.len and folder_access.status(folder_access.FOLDERS[stop.index]) == .unknown,
        .provider_onboarding_action => stop.index < PROVIDERS.len and actionAccented(provider_setup.readinessSnapshot(state), PROVIDERS[stop.index]),
        else => false,
    };
}

// ---- selectable text ------------------------------------------------------
//
// Descriptions, row notes, setup status/errors, user codes, and Details lines
// are content: drag, double-click word, triple-click block, Ctrl+C, Ctrl+A,
// right-click Copy / Select all, Escape to clear.

const TextBlock = enum(u8) {
    intro = 1,
    setup_title,
    setup_status,
    setup_user_code,
    setup_details,
    row_step,
    mcp_description,
    mcp_benefit_title,
    mcp_benefit_detail,
    mcp_note,
    folder_description,
    folder_row_status,
    folder_note,
};

fn blockId(kind: TextBlock, index: usize) u32 {
    return (@as(u32, @backingInt(kind)) << 8) | @as(u32, @intCast(index & 0xff));
}

const MAX_TEXT_LINES: usize = 128;
const MAX_LINE_BYTES: usize = 224;
const MAX_WRAP_LINES: usize = 3;

const TextLine = struct {
    /// `block << 8 | line number`; stable across frames.
    id: u32,
    block: u32,
    x: f32,
    y: f32,
    h: f32,
    font: f32,
    role: palette.FontRole,
    clip: palette.Rect,
    len: usize,
    bytes: [MAX_LINE_BYTES]u8,

    fn text(self: *const TextLine) []const u8 {
        return self.bytes[0..self.len];
    }

    /// Where glyphs are actually drawn (the I-beam region), clipped.
    fn box(self: *const TextLine) palette.Rect {
        const w = text_measure.textWidth(self.role, self.font, self.text());
        return rectIntersection(.{ .x = self.x, .y = self.y, .w = w + self.font * 0.35, .h = self.h }, self.clip);
    }
};

const TextPoint = struct { id: u32, offset: usize };

const TextRange = struct { start_line: usize, start: usize, end_line: usize, end: usize };

var text_lines: [MAX_TEXT_LINES]TextLine = undefined;
var text_line_count: usize = 0;
var sel_anchor: ?TextPoint = null;
var sel_focus: ?TextPoint = null;
var sel_dragging: bool = false;
/// Ctrl+A selects all only after the dialog body was clicked.
var text_surface_clicked: bool = false;
/// Right-click Copy / Select all menu origin.
var text_menu: ?palette.draw.Vec2 = null;
/// List band of the last provider list draw, for drag auto-scroll.
var last_list_rect: ?palette.Rect = null;

fn resetInput() void {
    clearTextSelection();
    clearCodeFieldNoFree();
    details_scroll_y = 0.0;
    details_max_scroll_y = 0.0;
    last_details_rect = null;
    text_surface_clicked = false;
    text_menu = null;
    keyboard_focus = null;
    focus_ring_visible = false;
}

fn clearTextSelection() void {
    sel_anchor = null;
    sel_focus = null;
    sel_dragging = false;
}

fn closeTextMenu() void {
    text_menu = null;
}

fn lineIndexFor(id: u32) ?usize {
    for (text_lines[0..text_line_count], 0..) |*line, index| {
        if (line.id == id) return index;
    }
    return null;
}

fn selectionRange() ?TextRange {
    const anchor = sel_anchor orelse return null;
    const focus = sel_focus orelse return null;
    const a = lineIndexFor(anchor.id) orelse return null;
    const f = lineIndexFor(focus.id) orelse return null;
    const a_off = @min(anchor.offset, text_lines[a].len);
    const f_off = @min(focus.offset, text_lines[f].len);
    if (a == f and a_off == f_off) return null;
    if (a < f or (a == f and a_off < f_off)) return .{ .start_line = a, .start = a_off, .end_line = f, .end = f_off };
    return .{ .start_line = f, .start = f_off, .end_line = a, .end = a_off };
}

/// Greedy word wrap into at most `max_lines` sub-slices of `value`; a line
/// keeps its trailing space so joined lines reproduce the source. The last
/// line takes the remainder (clipped when drawn, whole when copied).
fn wrapLines(value: []const u8, max_w: f32, font: f32, role: palette.FontRole, max_lines: usize, out: *[MAX_WRAP_LINES][]const u8) usize {
    var count: usize = 0;
    var start: usize = 0;
    const limit = @min(max_lines, MAX_WRAP_LINES);
    while (start < value.len and count < limit) {
        const rest = value[start..];
        if (count + 1 == limit or text_measure.textWidth(role, font, rest) <= max_w) {
            out[count] = rest;
            count += 1;
            break;
        }
        var end: usize = 0;
        for (rest, 0..) |byte, index| {
            if (byte != ' ') continue;
            if (text_measure.textPrefixWidth(role, rest, font, index) > max_w) break;
            end = index + 1;
        }
        if (end == 0) {
            out[count] = rest;
            count += 1;
            break;
        }
        out[count] = rest[0..end];
        count += 1;
        start += end;
    }
    return count;
}

/// Draws `value` as selectable text starting at `rect`'s top-left, wrapped
/// to `rect.w` over at most `max_lines` lines. Returns the height used.
fn drawSelectable(
    state: *runtime.AppState,
    kind: TextBlock,
    index: usize,
    rect: palette.Rect,
    value: []const u8,
    color: [4]f32,
    font: f32,
    role: palette.FontRole,
    clip: palette.Rect,
    max_lines: usize,
) f32 {
    const line_h = font * 1.25;
    var lines: [MAX_WRAP_LINES][]const u8 = undefined;
    const count = wrapLines(value, @max(rect.w, 1.0), font, role, max_lines, &lines);
    const block = blockId(kind, index);
    const line_clip = rectIntersection(.{ .x = rect.x, .y = rect.y, .w = rect.w, .h = line_h * @as(f32, @floatFromInt(@max(count, 1))) }, clip);
    for (lines[0..count], 0..) |line, n| {
        const y = rect.y + @as(f32, @floatFromInt(n)) * line_h;
        // An overflowing last line is cut at a glyph boundary and ends in an
        // ellipsis instead of a mid-glyph clip. The record keeps the whole
        // line, so copy and select-all still yield the full text, while its
        // clip limits hit-testing and highlight to the visible part.
        var visible_clip = line_clip;
        if (n + 1 == count and text_measure.textWidth(role, font, line) > rect.w) {
            const ellipsis_w = text_measure.textWidth(role, font, ELLIPSIS);
            const keep_w = text_measure.textPrefixWidth(role, line, font, fittingPrefixLen(line, rect.w - ellipsis_w, font, role));
            visible_clip = rectIntersection(.{ .x = rect.x, .y = y, .w = keep_w, .h = line_h }, line_clip);
            queueRoleText(state, .{ .x = rect.x + keep_w, .y = y, .w = ellipsis_w + font * 0.35, .h = line_h }, ELLIPSIS, color, font, role, line_clip);
        }
        queueRoleText(state, .{ .x = rect.x, .y = y, .w = rect.w, .h = line_h }, line, color, font, role, visible_clip);
        if (text_line_count >= MAX_TEXT_LINES) continue;
        const entry = &text_lines[text_line_count];
        entry.* = .{
            .id = (block << 8) | @as(u32, @intCast(n)),
            .block = block,
            .x = rect.x,
            .y = y,
            .h = line_h,
            .font = font,
            .role = role,
            .clip = visible_clip,
            .len = @min(line.len, MAX_LINE_BYTES),
            .bytes = undefined,
        };
        @memcpy(entry.bytes[0..entry.len], line[0..entry.len]);
        text_line_count += 1;
    }
    return line_h * @as(f32, @floatFromInt(count));
}

const ELLIPSIS = "…";

/// Longest UTF-8-boundary prefix of `value` whose measured width fits `max_w`.
fn fittingPrefixLen(value: []const u8, max_w: f32, font: f32, role: palette.FontRole) usize {
    var fit: usize = 0;
    var index: usize = 0;
    while (index < value.len) {
        const step = std.unicode.utf8ByteSequenceLength(value[index]) catch 1;
        index = @min(index + step, value.len);
        if (text_measure.textPrefixWidth(role, value, font, index) > max_w) break;
        fit = index;
    }
    return fit;
}

/// Byte offset in `line` nearest to x, snapped to a UTF-8 boundary.
fn lineByteAtX(line: *const TextLine, x: f32) usize {
    const value = line.text();
    if (x <= line.x) return 0;
    var previous_boundary: usize = 0;
    var previous_w: f32 = 0.0;
    var index: usize = 0;
    while (index < value.len) {
        const step = std.unicode.utf8ByteSequenceLength(value[index]) catch 1;
        index = @min(index + step, value.len);
        const w = text_measure.textPrefixWidth(line.role, value, line.font, index);
        if (line.x + (previous_w + w) * 0.5 >= x) return previous_boundary;
        previous_boundary = index;
        previous_w = w;
    }
    return value.len;
}

fn textLineAt(x: f32, y: f32) ?usize {
    for (text_lines[0..text_line_count], 0..) |*line, index| {
        if (pointInRect(x, y, line.box())) return index;
    }
    return null;
}

/// Caret under the pointer, clamped to the nearest visible line while
/// dragging past text edges.
fn textPointNear(x: f32, y: f32) ?TextPoint {
    var best: ?usize = null;
    var best_distance: f32 = std.math.inf(f32);
    for (text_lines[0..text_line_count], 0..) |*line, index| {
        if (line.clip.h <= 0.0 or line.clip.w <= 0.0) continue;
        const top = @max(line.y, line.clip.y);
        const bottom = @min(line.y + line.h, line.clip.y + line.clip.h);
        const distance = if (y < top) top - y else if (y >= bottom) y - bottom else 0.0;
        if (distance < best_distance) {
            best_distance = distance;
            best = index;
        }
    }
    const index = best orelse return null;
    const line = &text_lines[index];
    const top = @max(line.y, line.clip.y);
    const bottom = @min(line.y + line.h, line.clip.y + line.clip.h);
    // Above the first line of a stack selects from its start; below the
    // last selects to its end, like a text editor.
    const offset = if (y < top and best_distance > 0.0 and isFirstLineAbove(index, y))
        0
    else if (y >= bottom and best_distance > 0.0 and isLastLineBelow(index, y))
        line.len
    else
        lineByteAtX(line, x);
    return .{ .id = line.id, .offset = offset };
}

fn isFirstLineAbove(index: usize, y: f32) bool {
    for (text_lines[0..text_line_count], 0..) |*line, other| {
        if (other != index and line.y < text_lines[index].y and line.y + line.h > y) return false;
    }
    return true;
}

fn isLastLineBelow(index: usize, y: f32) bool {
    for (text_lines[0..text_line_count], 0..) |*line, other| {
        if (other != index and line.y > text_lines[index].y and line.y < y) return false;
    }
    return true;
}

fn isWordByte(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '_' or byte == '-' or byte >= 0x80;
}

fn beginTextSelection(line_index: usize, x: f32, clicks: u8) void {
    const line = &text_lines[line_index];
    const offset = lineByteAtX(line, x);
    if (clicks >= 3) {
        // Whole block: every line of this paragraph, row note, or command.
        var first = line_index;
        while (first > 0 and text_lines[first - 1].block == line.block) first -= 1;
        var last = line_index;
        while (last + 1 < text_line_count and text_lines[last + 1].block == line.block) last += 1;
        sel_anchor = .{ .id = text_lines[first].id, .offset = 0 };
        sel_focus = .{ .id = text_lines[last].id, .offset = text_lines[last].len };
        sel_dragging = false;
    } else if (clicks == 2) {
        const value = line.text();
        var start = @min(offset, value.len);
        var end = start;
        while (start > 0 and isWordByte(value[start - 1])) start -= 1;
        while (end < value.len and isWordByte(value[end])) end += 1;
        sel_anchor = .{ .id = line.id, .offset = start };
        sel_focus = .{ .id = line.id, .offset = end };
        sel_dragging = false;
    } else {
        sel_anchor = .{ .id = line.id, .offset = offset };
        sel_focus = sel_anchor;
        sel_dragging = true;
    }
}

fn selectAllText(state: *runtime.AppState) void {
    if (text_line_count == 0) return;
    const last = &text_lines[text_line_count - 1];
    sel_anchor = .{ .id = text_lines[0].id, .offset = 0 };
    sel_focus = .{ .id = last.id, .offset = last.len };
    sel_dragging = false;
    state.markDirty();
}

/// Selected text: lines of one block join as drawn (wrapping kept their
/// spaces); separate blocks join with a newline.
fn selectedTextAlloc(allocator: std.mem.Allocator) !?[]u8 {
    const range = selectionRange() orelse return null;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var index = range.start_line;
    while (index <= range.end_line) : (index += 1) {
        const line = &text_lines[index];
        const from = if (index == range.start_line) range.start else 0;
        const to = if (index == range.end_line) range.end else line.len;
        if (index > range.start_line and line.block != text_lines[index - 1].block) try out.append(allocator, '\n');
        if (to > from) try out.appendSlice(allocator, line.text()[from..to]);
    }
    if (out.items.len == 0) {
        out.deinit(allocator);
        return null;
    }
    return try out.toOwnedSlice(allocator);
}

fn copySelection(state: *runtime.AppState) void {
    const text = (selectedTextAlloc(state.allocator) catch {
        state.setSidebarNotice("Failed to copy selection.");
        return;
    }) orelse return;
    defer state.allocator.free(text);
    state.setSidebarNotice(if (state.setClipboardText(text)) "Copied selection." else "Failed to copy selection.");
    state.markDirty();
}

// Selection highlight: one rect per selected span, clipped to its line.
fn drawTextSelection(state: *runtime.AppState) void {
    const range = selectionRange() orelse return;
    const fill = paletteColor(theme.withAlpha(theme.selection(), 90));
    var index = range.start_line;
    while (index <= range.end_line) : (index += 1) {
        const line = &text_lines[index];
        const from = if (index == range.start_line) range.start else 0;
        const to = if (index == range.end_line) range.end else line.len;
        const x0 = line.x + text_measure.textPrefixWidth(line.role, line.text(), line.font, from);
        var x1 = line.x + text_measure.textPrefixWidth(line.role, line.text(), line.font, to);
        // A selection running on past this line also covers its line break.
        if (index < range.end_line) x1 += line.font * 0.35;
        if (x1 <= x0) continue;
        state.palette_overlay_batch.roundedRectClipped(state.allocator, .{ .x = x0, .y = line.y, .w = x1 - x0, .h = line.h }, fill, theme.scaledUi(2.0), line.clip) catch {};
    }
}

const TEXT_MENU_ROWS = [_][]const u8{ "Copy", "Select all" };

const TextMenuLayout = struct { menu: palette.Rect, rows: [TEXT_MENU_ROWS.len]palette.Rect };

fn textMenuLayout(origin: palette.draw.Vec2) TextMenuLayout {
    const pad = theme.scaledUi(context_menu.PAD_UI);
    const row_h = theme.scaledUi(context_menu.ROW_HEIGHT_UI);
    const w = theme.scaledUi(150.0);
    const h = pad * 2.0 + row_h * @as(f32, @floatFromInt(TEXT_MENU_ROWS.len));
    const x = theme.clampf(origin.x, 0.0, @max(frame_w - w, 0.0));
    const y = theme.clampf(origin.y, 0.0, @max(frame_h - h, 0.0));
    var layout: TextMenuLayout = .{ .menu = .{ .x = x, .y = y, .w = w, .h = h }, .rows = undefined };
    for (&layout.rows, 0..) |*row, index| row.* = .{ .x = x + pad, .y = y + pad + row_h * @as(f32, @floatFromInt(index)), .w = w - pad * 2.0, .h = row_h };
    return layout;
}

fn drawTextMenu(state: *runtime.AppState) void {
    const origin = text_menu orelse return;
    const layout = textMenuLayout(origin);
    const panel = context_menu.queuePanel(state, layout.menu);
    const has_selection = selectionRange() != null;
    const mx = state.transcript_controller.palette_mouse_x;
    const my = state.transcript_controller.palette_mouse_y;
    for (TEXT_MENU_ROWS, layout.rows, 0..) |label, rect, index| {
        const enabled = index != 0 or has_selection;
        const hovered = enabled and pointInRect(mx, my, rect);
        if (hovered) context_menu.queueRowHighlight(state, rect);
        context_menu.queueLabel(state, rect, label, context_menu.labelColor(enabled, hovered), 0.0, 0.0, panel);
    }
}

// ---- pointer routing --------------------------------------------------------

/// True when (x, y) is on one of this dialog's controls (buttons, Copy).
fn controlAt(state: *const runtime.AppState, x: f32, y: f32) bool {
    for (state.palette_modal_hits.items) |hit| {
        if (ownsAction(hit.action) and pointInRect(x, y, hit.rect)) return true;
    }
    return false;
}

/// Pointer buttons for the topmost onboarding dialog, ahead of the shared
/// modal hit routing: the text menu, the setup terminal, and text selection.
/// Returns false to let the shared routing handle the controls and scrim.
pub fn handleMouseButton(state: *runtime.AppState, x: f32, y: f32, button: u8, down: bool, clicks: u8) bool {
    if (!onTop(state)) return false;
    if (text_menu) |origin| {
        if (!down) return true;
        const layout = textMenuLayout(origin);
        text_menu = null;
        if (button == 1 and pointInRect(x, y, layout.menu)) {
            if (pointInRect(x, y, layout.rows[0])) {
                copySelection(state);
            } else if (pointInRect(x, y, layout.rows[1])) {
                selectAllText(state);
            }
        }
        state.markDirty();
        return true;
    }
    const setup = &state.settings_controller.provider_setup;
    if (providerVisible(state) and setup.dock != null and !setup.engine_active and terminal_panel.handleStandaloneMouseButton(state, x, y, button, down)) {
        if (down) clearTextSelection();
        state.markDirty();
        return true;
    }
    if (providerVisible(state) and setup.engine_active and code_field_rect.w > 0.0 and button == 1) {
        if (!down and code_field_dragging) {
            code_field_dragging = false;
            code_field.moveTo(codeFieldOffsetAtX(x), true);
            state.markDirty();
            return true;
        }
        if (down and pointInRect(x, y, code_field_rect)) {
            clearTextSelection();
            code_field_focused = true;
            focus_ring_visible = false;
            keyboard_focus = .{ .action = .provider_onboarding_open_guide, .index = SUB_CODE_FIELD };
            const offset = codeFieldOffsetAtX(x);
            if (clicks >= 3) {
                code_field.selectLineAt(offset);
            } else if (clicks == 2) {
                code_field.selectWordAt(offset);
            } else {
                code_field.moveTo(offset, false);
                code_field_dragging = true;
            }
            state.markDirty();
            return true;
        } else if (down and code_field_focused) {
            code_field_focused = false;
        }
    }
    switch (button) {
        1 => {
            if (!down) {
                if (!sel_dragging) return false;
                sel_dragging = false;
                if (textPointNear(x, y)) |point| sel_focus = point;
                state.markDirty();
                return true;
            }
            if (controlAt(state, x, y)) return false;
            if (pointInRect(x, y, active_modal)) text_surface_clicked = true;
            if (textLineAt(x, y)) |index| {
                beginTextSelection(index, x, clicks);
                state.markDirty();
                return true;
            }
            if (sel_anchor != null) {
                clearTextSelection();
                state.markDirty();
            }
            return false;
        },
        3 => {
            if (!pointInRect(x, y, active_modal)) return false;
            if (down) {
                text_surface_clicked = true;
                text_menu = .{ .x = x, .y = y };
                state.markDirty();
            }
            return true;
        },
        else => return false,
    }
}

/// Pointer motion: selection drag (auto-scrolling the provider list past its
/// edges) and the setup terminal (mouse-aware TUIs, its own drag select).
pub fn handleMouseMotion(state: *runtime.AppState, x: f32, y: f32, buttons: palette.event.ButtonState) bool {
    if (!onTop(state)) return false;
    if (code_field_dragging) {
        if (!buttons.left) {
            code_field_dragging = false;
            return false;
        }
        code_field.moveTo(codeFieldOffsetAtX(x), true);
        state.markDirty();
        return true;
    }
    if (sel_dragging) {
        if (!buttons.left) {
            sel_dragging = false;
            return false;
        }
        const sc = &state.settings_controller;
        if (last_list_rect) |list| {
            const step = theme.scaledUi(18.0);
            if (y < list.y) {
                sc.provider_onboarding_scroll_y = @max(sc.provider_onboarding_scroll_y - step, 0.0);
            } else if (y > list.y + list.h) {
                sc.provider_onboarding_scroll_y = @min(sc.provider_onboarding_scroll_y + step, sc.provider_onboarding_max_scroll_y);
            }
        }
        if (textPointNear(x, y)) |point| sel_focus = point;
        state.markDirty();
        return true;
    }
    const setup = &state.settings_controller.provider_setup;
    if (providerVisible(state) and setup.dock != null and !setup.engine_active and terminal_panel.handleStandaloneMouseMotion(state, x, y, buttons)) {
        state.markDirty();
        return true;
    }
    return false;
}

/// Wheel: Details panel, legacy setup terminal, or the provider list.
pub fn handleWheel(state: *runtime.AppState, width: f32, height: f32, x: f32, y: f32, wheel_y: f32) bool {
    if (!providerVisible(state) or coveredByHigherModal(state)) return false;
    closeTextMenu();
    const setup = &state.settings_controller.provider_setup;
    if (setup.engine_active) {
        if (last_details_rect) |box| {
            if (pointInRect(x, y, box) and details_max_scroll_y > 0.0) {
                details_scroll_y = theme.clampf(details_scroll_y - wheel_y * theme.scaledUi(36.0), 0.0, details_max_scroll_y);
                state.markDirty();
            }
        }
        return true;
    }
    if (setup.dock != null) {
        if (terminal_panel.handleStandaloneWheel(state, x, y, wheel_y)) state.markDirty();
        return true;
    }
    const layout = providerLayoutFor(state, width, height);
    state.settings_controller.provider_onboarding_scroll_y = theme.clampf(
        state.settings_controller.provider_onboarding_scroll_y - wheel_y * theme.scaledUi(48.0),
        0.0,
        layout.max_scroll_y,
    );
    state.markDirty();
    return true;
}

/// OS cursor over the topmost onboarding dialog; null when none is on top.
pub fn systemCursorAt(state: *runtime.AppState, x: f32, y: f32) ?palette.platform.CursorShape {
    if (!onTop(state)) return null;
    if (sel_dragging or code_field_dragging) return .text;
    if (text_menu) |origin| {
        const layout = textMenuLayout(origin);
        if (pointInRect(x, y, layout.menu)) return if (pointInRect(x, y, layout.rows[0]) and selectionRange() == null) .default else .pointer;
    }
    const setup = &state.settings_controller.provider_setup;
    if (providerVisible(state) and setup.engine_active and code_field_rect.w > 0.0 and pointInRect(x, y, code_field_rect)) {
        return .text;
    }
    if (providerVisible(state) and setup.dock != null and !setup.engine_active) {
        if (terminal_panel.standaloneCursorAt(state, x, y)) |cursor| return cursor;
    }
    if (controlAt(state, x, y)) return .pointer;
    if (textLineAt(x, y) != null) return .text;
    return .default;
}

// ---- rendering --------------------------------------------------------------

/// Draws whichever onboarding dialog is showing. Hits and Tab stops are
/// rebuilt from the same layout first, so the focus ring matches this frame
/// even after a key moved the list.
pub fn render(state: *runtime.AppState, width: f32, height: f32) void {
    text_line_count = 0;
    last_list_rect = null;
    last_details_rect = null;
    if (!providerVisible(state) and !mcpVisible(state) and !folderVisible(state)) return;
    layoutPass(state, width, height, noQueue);
    if (providerVisible(state)) {
        renderProvider(state, width, height);
    } else if (mcpVisible(state)) {
        renderMcp(state, width, height);
    } else {
        renderFolder(state, width, height);
    }
    drawTextSelection(state);
    drawFocusRing(state);
    drawTextMenu(state);
}

// Renders "Which AI do you use?", the unified engine setup screen, or the
// legacy setup terminal view (Settings updates / remote machines).
fn renderProvider(state: *runtime.AppState, width: f32, height: f32) void {
    const sc = &state.settings_controller;
    if (sc.provider_setup.engine_active) {
        renderEngineSetup(state, width, height);
        return;
    }

    const layout = providerLayoutFor(state, width, height);
    const modal = layout.modal;
    drawChrome(state, width, height, modal);
    const pad = theme.scaledUi(PAD_UI);
    const content_w = modal.w - pad * 2.0;
    var y = modal.y + pad;

    const runtime_label = provider_setup.targetLabel(state);
    const tool = if (sc.provider_setup.dock != null) sc.provider_setup.tool else null;
    var heading_buf: [160]u8 = undefined;
    const heading = if (tool) |value|
        std.fmt.bufPrint(&heading_buf, "Connect {s} on {s}", .{ value.displayName(), runtime_label orelse "the other computer" }) catch "Connect a tool"
    else if (runtime_label) |label|
        std.fmt.bufPrint(&heading_buf, "Which AI do you use on {s}?", .{label}) catch "Which AI do you use?"
    else
        "Which AI do you use?";
    queueRoleText(state, .{ .x = modal.x + pad, .y = y, .w = content_w, .h = theme.scaledUi(28.0) }, heading, theme.COLOR_WHITE, theme.scaledUi(22.0), TEXT_ROLE, modal);
    y += theme.scaledUi(34.0);
    const intro_size = theme.scaledUi(13.5);
    var intro_buf: [200]u8 = undefined;
    const intro = if (tool != null)
        "Sign in so your agents can push branches and open pull requests."
    else if (runtime_label) |label|
        std.fmt.bufPrint(&intro_buf, "Set up on {s}, not this computer.", .{label}) catch "Set up on the remote machine."
    else
        "Pick one to set up and start chatting. You can add others anytime.";
    _ = drawSelectable(state, .intro, 0, .{ .x = modal.x + pad, .y = y, .w = content_w, .h = 0.0 }, intro, theme.COLOR_TEXT_SUBTLE, intro_size, TEXT_ROLE, modal, 1);

    if (sc.provider_setup.dock != null) {
        renderSetup(state, layout);
        var label_buf: [96]u8 = undefined;
        const primary_label = setupPrimaryLabel(state, &label_buf);
        const setup_footer = setupFooter(layout, primary_label);
        drawButton(state, setup_footer.back, setupSecondaryLabel(state), theme.COLOR_PANEL_ALT, null);
        if (primary_label) |label| drawButton(state, setup_footer.check, label, theme.accent(), null);
        return;
    }

    const snapshot = provider_setup.readinessSnapshot(state);
    const footer = providerFooter(layout);
    const scroll_y = theme.clampf(sc.provider_onboarding_scroll_y, 0.0, layout.max_scroll_y);
    last_list_rect = layout.list;

    for (0..PRIMARY_PROVIDERS.len) |index| {
        const slot = rowSlot(state, index) orelse continue;
        const row = rowRect(layout, slot, scroll_y);
        if (row.y + row.h <= layout.list.y or row.y >= layout.list.y + layout.list.h) continue;
        renderRow(state, row, index, PROVIDERS[index], snapshot, layout.list);
    }
    if (layout.has_more_toggle) {
        const toggle = moreToggleRect(layout, scroll_y);
        if (toggle.y + toggle.h > layout.list.y and toggle.y < layout.list.y + layout.list.h) {
            renderMoreToggle(state, toggle, layout.list);
        }
    }
    for (PRIMARY_PROVIDERS.len..PROVIDERS.len) |index| {
        const slot = rowSlot(state, index) orelse continue;
        const row = rowRect(layout, slot, scroll_y);
        if (row.y + row.h <= layout.list.y or row.y >= layout.list.y + layout.list.h) continue;
        renderRow(state, row, index, PROVIDERS[index], snapshot, layout.list);
    }
    if (layout.max_scroll_y > 0.0) renderScrollbar(state, layout, scroll_y);

    drawButton(state, footer.close, "Not now", theme.COLOR_PANEL_ALT, null);
}

// Renders the shared engine-driven setup view: title, progress bar, plain line,
// optional choice buttons, optional sign-in extras (short code, pasted code
// field, reopen page), expandable Details panel, and footer controls.
fn renderEngineSetup(state: *runtime.AppState, width: f32, height: f32) void {
    const setup = &state.settings_controller.provider_setup;
    const snap = setup.engine_snapshot;
    const active = !provider_setup.isTerminalPhase(snap.phase);
    const layout = engineSetupLayout(state, width, height);
    const modal = layout.modal;
    drawChrome(state, width, height, modal);

    const pad = theme.scaledUi(PAD_UI);
    const content_w = modal.w - pad * 2.0;
    const name = provider_setup.displayName(setup.engine_provider);

    var title_buf: [96]u8 = undefined;
    const title = std.fmt.bufPrint(&title_buf, "Setting up {s}", .{name}) catch "Setting up";
    _ = drawSelectable(state, .setup_title, 0, .{ .x = modal.x + pad, .y = layout.title_y, .w = content_w, .h = 0.0 }, title, theme.COLOR_WHITE, theme.scaledUi(22.0), TEXT_ROLE, modal, 1);

    if (layout.progress_bar) |bar| {
        const radius = bar.h * 0.5;
        state.palette_overlay_batch.panel(
            state.allocator,
            snapRect(bar),
            paletteColor(theme.sink(theme.COLOR_PANEL_ALT, 0.08)),
            paletteColor(theme.withAlpha(theme.COLOR_PANEL_MUTED, 140)),
            radius,
            crispStroke(1.0),
        ) catch {};
        const frac = theme.clampf(provider_setup.progressFraction(snap), 0.04, 1.0);
        const fill_w = @max(bar.w * frac, bar.h);
        state.palette_overlay_batch.roundedRect(
            state.allocator,
            .{ .x = bar.x, .y = bar.y, .w = @min(fill_w, bar.w), .h = bar.h },
            paletteColor(theme.accent()),
            radius,
        ) catch {};
    }

    var status_buf: [240]u8 = undefined;
    const status_line = if (active and expectsPastedCodeNow(snap))
        PASTE_CODE_HINT
    else
        provider_setup.phaseMessage(name, snap, &status_buf);
    const status_color = switch (snap.phase) {
        .ready => theme.success(),
        .failed => theme.COLOR_YELLOW,
        .cancelled => theme.COLOR_TEXT_MUTED,
        else => theme.COLOR_TEXT_SUBTLE,
    };
    _ = drawSelectable(state, .setup_status, 0, .{ .x = modal.x + pad, .y = layout.status_y, .w = content_w, .h = 0.0 }, status_line, status_color, theme.scaledUi(14.0), TEXT_ROLE, modal, 2);

    if (layout.choice_count > 0) {
        for (snap.choices[0..layout.choice_count], 0..) |choice, index| {
            renderEngineChoice(state, engineChoiceRect(layout, index), choice.label);
        }
    }

    if (layout.user_code_card) |card| {
        if (snap.user_code) |code| {
            state.palette_overlay_batch.panel(
                state.allocator,
                snapRect(card),
                paletteColor(theme.sink(theme.COLOR_PANEL_ALT, 0.05)),
                paletteColor(theme.withAlpha(theme.COLOR_PANEL_MUTED, 190)),
                theme.scaledUi(8.0),
                crispStroke(1.0),
            ) catch {};
            const code_font = theme.scaledUi(16.0);
            const code_h = code_font * 1.25;
            const label_x = card.x + theme.scaledUi(14.0);
            const label_y = card.y + (card.h - code_h) * 0.5;
            const right_x = if (layout.user_code_copy) |copy| copy.x - theme.scaledUi(12.0) else card.x + card.w - theme.scaledUi(14.0);
            _ = drawSelectable(state, .setup_user_code, 0, .{ .x = label_x, .y = label_y, .w = @max(right_x - label_x, 0.0), .h = 0.0 }, code, theme.COLOR_WHITE, code_font, .mono, card, 1);
            if (layout.user_code_copy) |copy_rect| {
                const copied = setup.user_code_copied_until_ms != 0;
                drawButton(state, copy_rect, if (copied) "Copied" else "Copy code", if (copied) theme.accent() else theme.COLOR_PANEL_MUTED, null);
            }
        }
    }

    if (layout.code_field) |field_rect| {
        renderCodeField(state, field_rect);
    }
    if (layout.code_submit) |submit_rect| {
        drawButton(state, submit_rect, "Continue", theme.accent(), null);
    }

    if (layout.reopen_btn) |reopen_rect| {
        drawButton(state, reopen_rect, "Open the page again", theme.COLOR_PANEL_MUTED, null);
    }
    if (layout.have_code_btn) |code_btn_rect| {
        drawButton(state, code_btn_rect, "I have a code", theme.COLOR_PANEL_ALT, null);
    }

    if (layout.details_box) |box| {
        renderDetailsBox(state, box, setup.engine_details);
    }

    drawButton(state, layout.details_toggle, if (setup.details_open) "Hide details" else "Details", theme.COLOR_PANEL_ALT, null);
    if (layout.secondary_btn) |rect| {
        drawButton(state, rect, if (active) "Cancel" else "Back", theme.COLOR_PANEL_ALT, null);
    }
    if (layout.primary_btn) |rect| {
        drawButton(state, rect, "Try again", theme.accent(), null);
    }
}

fn renderEngineChoice(state: *runtime.AppState, rect: palette.Rect, label: []const u8) void {
    const hovered = pointInRect(state.transcript_controller.palette_mouse_x, state.transcript_controller.palette_mouse_y, rect);
    const fill = if (hovered) theme.raise(theme.COLOR_PANEL_ALT, 0.08) else theme.sink(theme.COLOR_PANEL_ALT, 0.02);
    const border = if (hovered) theme.accent() else theme.withAlpha(theme.COLOR_PANEL_MUTED, 190);
    state.palette_overlay_batch.panel(state.allocator, snapRect(rect), paletteColor(fill), paletteColor(border), theme.scaledUi(8.0), crispStroke(1.0)) catch {};
    const font = theme.scaledUi(14.0);
    const line_h = font * 1.25;
    queueRoleText(state, .{
        .x = rect.x + theme.scaledUi(14.0),
        .y = rect.y + (rect.h - line_h) * 0.5,
        .w = @max(rect.w - theme.scaledUi(28.0), 0.0),
        .h = line_h,
    }, label, theme.COLOR_WHITE, font, TEXT_ROLE, rect);
}

fn renderCodeField(state: *runtime.AppState, rect: palette.Rect) void {
    const hovered = pointInRect(state.transcript_controller.palette_mouse_x, state.transcript_controller.palette_mouse_y, rect);
    const border = if (code_field_focused) theme.accent() else if (hovered) theme.raise(theme.COLOR_PANEL_MUTED, 0.12) else theme.COLOR_PANEL_MUTED;
    state.palette_overlay_batch.panel(state.allocator, snapRect(rect), paletteColor(theme.sink(theme.COLOR_PANEL_ALT, 0.08)), paletteColor(border), theme.scaledUi(7.0), crispStroke(1.0)) catch {};

    const pad_x = theme.scaledUi(10.0);
    const font = theme.scaledUi(13.5);
    const line_h = font * 1.25;
    const text_x = rect.x + pad_x;
    const text_y = rect.y + (rect.h - line_h) * 0.5;
    const inner_w = @max(rect.w - pad_x * 2.0, 1.0);
    code_field_text_x = text_x;
    const clip: palette.Rect = .{ .x = text_x, .y = rect.y + theme.scaledUi(2.0), .w = inner_w, .h = @max(rect.h - theme.scaledUi(4.0), 1.0) };

    const value = code_field.value();
    if (value.len == 0) {
        queueRoleText(state, .{ .x = text_x, .y = text_y, .w = inner_w, .h = line_h }, "Paste code here", theme.COLOR_TEXT_MUTED, font, TEXT_ROLE, clip);
    } else {
        if (code_field.selection()) |sel| {
            const x0 = text_x + text_measure.textPrefixWidth(.mono, value, font, sel.start);
            const x1 = text_x + text_measure.textPrefixWidth(.mono, value, font, sel.end);
            if (x1 > x0) {
                state.palette_overlay_batch.roundedRectClipped(state.allocator, .{ .x = x0, .y = text_y, .w = x1 - x0, .h = line_h }, paletteColor(theme.withAlpha(theme.selection(), 100)), theme.scaledUi(2.0), clip) catch {};
            }
        }
        queueRoleText(state, .{ .x = text_x, .y = text_y, .w = inner_w, .h = line_h }, value, theme.COLOR_WHITE, font, .mono, clip);
    }

    if (code_field_focused) {
        const caret_x = @round(text_x + text_measure.textPrefixWidth(.mono, value, font, code_field.cursor));
        const caret_w = crispStroke(1.5);
        state.palette_overlay_batch.roundedRectClipped(state.allocator, .{ .x = caret_x, .y = text_y, .w = caret_w, .h = line_h }, paletteColor(theme.COLOR_WHITE), 0.0, clip) catch {};
    }
}

fn renderDetailsBox(state: *runtime.AppState, box: palette.Rect, text: []const u8) void {
    last_details_rect = box;
    state.palette_overlay_batch.panel(
        state.allocator,
        snapRect(box),
        paletteColor(theme.sink(theme.COLOR_PANEL_ALT, 0.09)),
        paletteColor(theme.withAlpha(theme.COLOR_PANEL_MUTED, 160)),
        theme.scaledUi(8.0),
        crispStroke(1.0),
    ) catch {};

    const pad = theme.scaledUi(10.0);
    const clip: palette.Rect = .{
        .x = box.x + pad,
        .y = box.y + pad,
        .w = @max(box.w - pad * 2.0, 1.0),
        .h = @max(box.h - pad * 2.0, 1.0),
    };
    const font = theme.scaledUi(11.5);
    const line_h = font * 1.3;
    const body = if (text.len > 0) text else "No details yet.";

    // First pass: measure total line count for clamping scroll offset.
    var line_count: usize = 0;
    var count_it = std.mem.splitScalar(u8, body, '\n');
    while (count_it.next()) |_| line_count += 1;
    const content_h = @as(f32, @floatFromInt(line_count)) * line_h;
    details_max_scroll_y = @max(content_h - clip.h, 0.0);
    details_scroll_y = theme.clampf(details_scroll_y, 0.0, details_max_scroll_y);

    var y = clip.y - details_scroll_y;
    var idx: usize = 0;
    var it = std.mem.splitScalar(u8, body, '\n');
    while (it.next()) |raw_line| : (idx += 1) {
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        if (y + line_h > clip.y and y < clip.y + clip.h) {
            if (line.len > 0) {
                _ = drawSelectable(state, .setup_details, idx, .{ .x = clip.x, .y = y, .w = clip.w, .h = 0.0 }, line, theme.COLOR_TEXT_MUTED, font, .mono, clip, 1);
            }
        }
        y += line_h;
    }
}

fn renderMoreToggle(state: *runtime.AppState, rect: palette.Rect, clip: palette.Rect) void {
    const visible = rectIntersection(rect, clip);
    if (visible.w <= 0.0 or visible.h <= 0.0) return;
    const hovered = pointInRect(state.transcript_controller.palette_mouse_x, state.transcript_controller.palette_mouse_y, visible);
    const fill = if (hovered) theme.raise(theme.COLOR_PANEL_ALT, 0.05) else theme.COLOR_PANEL;
    const border = if (hovered) theme.withAlpha(theme.COLOR_PANEL_MUTED, 220) else theme.withAlpha(theme.COLOR_PANEL_MUTED, 120);
    state.palette_overlay_batch.panelClipped(state.allocator, snapRect(rect), paletteColor(fill), paletteColor(border), theme.scaledUi(7.0), crispStroke(1.0), clip) catch {};
    const label: []const u8 = "More";
    const font = theme.scaledUi(13.0);
    const line_h = font * 1.25;
    const label_w = text_measure.textWidth(TEXT_ROLE, font, label);
    queueRoleText(state, .{
        .x = rect.x + (rect.w - label_w) * 0.5,
        .y = rect.y + (rect.h - line_h) * 0.5,
        .w = label_w + theme.scaledUi(2.0),
        .h = line_h,
    }, label, if (hovered) theme.COLOR_WHITE else theme.COLOR_TEXT_MUTED, font, TEXT_ROLE, visible);
}

// Inline sign-in / install terminal shown in place of the provider list.
fn renderSetup(state: *runtime.AppState, layout: ProviderLayout) void {
    const setup = &state.settings_controller.provider_setup;
    const dock = setup.dock orelse return;
    const name = setup.subjectName();
    // A tool's readiness is its own probe on the target runtime.
    const readiness = provider_setup.subjectReadiness(state);
    var title_buf: [96]u8 = undefined;
    const verb: []const u8 = switch (setup.mode) {
        .install => "install",
        .sign_in => "sign-in",
        .update => "update",
    };
    var title_buf_wide: [192]u8 = undefined;
    const title = if (provider_setup.targetLabel(state)) |label|
        std.fmt.bufPrint(&title_buf_wide, "{s} {s} on {s}", .{ name, verb, label }) catch name
    else
        std.fmt.bufPrint(&title_buf, "{s} {s}", .{ name, verb }) catch name;
    var status_buf: [240]u8 = undefined;
    const updating = setup.mode == .update and setup.status == .running;
    const status: []const u8, const status_color = if (readiness == .ready and !updating)
        .{ std.fmt.bufPrint(&status_buf, "{s} is ready.", .{name}) catch "Ready.", theme.success() }
    else switch (setup.status) {
        .running => if (setup.tool != null and setup.mode == .sign_in) blk: {
            // The code is the one thing the user must carry to GitHub, so it
            // leads the header rather than hiding in the terminal.
            const code = setup.deviceCode() orelse break :blk .{ "Starting GitHub sign-in. Your one-time code appears here in a moment.", theme.COLOR_TEXT_MUTED };
            break :blk .{ std.fmt.bufPrint(&status_buf, "Your one-time code: {s}  ·  Copy code & open GitHub, paste it at github.com/login/device, and approve. This finishes on its own.", .{code}) catch code, theme.COLOR_WHITE };
        } else .{ "Follow the steps in the terminal. Click a link to open it, or drag to select and copy it.", theme.COLOR_TEXT_MUTED },
        .succeeded, .failed => blk: {
            const row_note = setup.currentNote();
            if (setup.status == .succeeded and setup.mode == .install and row_note == .installed_sign_in_next) {
                const installed = if (setup.tool) |tool| tool.installedName() else name;
                break :blk .{ std.fmt.bufPrint(&status_buf, "{s} installed. Sign in to {s} to finish setting it up.", .{ installed, name }) catch "Installed. Sign in next.", theme.success() };
            }
            if (row_note == .signed_in_unverified) if (provider_setup.targetLabel(state)) |label| {
                break :blk .{ std.fmt.bufPrint(&status_buf, "Signed in on {s}. This runtime version can't confirm accounts, so Verde trusts the sign-in.", .{label}) catch "Signed in.", theme.success() };
            };
            const text = noteText(row_note, true) orelse "Finished.";
            break :blk .{ text, noteColor(row_note) };
        },
        .idle => .{ "", theme.COLOR_TEXT_MUTED },
    };
    const header_y = layout.list.y;
    _ = drawSelectable(state, .setup_title, 0, .{ .x = layout.list.x, .y = header_y, .w = layout.list.w, .h = 0.0 }, title, theme.COLOR_WHITE, theme.scaledUi(14.5), TEXT_ROLE, layout.modal, 1);
    _ = drawSelectable(state, .setup_status, 0, .{ .x = layout.list.x, .y = header_y + theme.scaledUi(22.0), .w = layout.list.w, .h = 0.0 }, status, status_color, theme.scaledUi(12.5), TEXT_ROLE, layout.modal, 2);
    const term_rect = setupTerminalRect(layout);
    // Fit the font so a QR code and the lines after it fit; the panel then
    // resizes the session (and the remote PTY) to the new grid. The slack
    // covers the panel's edge padding.
    if (dock.fitFontToArea(term_rect.w - theme.scaledUi(24.0), term_rect.h - theme.scaledUi(8.0), provider_setup.SETUP_TERMINAL_MIN_COLS, provider_setup.SETUP_TERMINAL_MIN_ROWS, state.app_config.terminal_font_size)) state.markDirty();
    terminal_panel.renderStandaloneDock(state, term_rect, dock);
    const stroke = crispStroke(1.0);
    state.palette_overlay_batch.rectBorder(state.allocator, snapRect(term_rect), paletteColor(if (setup.status == .running) theme.accent() else theme.COLOR_PANEL_MUTED), theme.scaledUi(8.0), stroke) catch {};
}

/// Row-note text: `long` for the setup view header, short for a row.
fn noteText(row_note: provider_setup.RowNote, long: bool) ?[]const u8 {
    return switch (row_note) {
        .none => null,
        .install_finished, .sign_in_finished => "Finished. Checking your account…",
        .failed => if (long) "The command did not finish. Go back to try again, or copy the command and run it yourself." else "That did not finish. Try again, or run it yourself.",
        .copied => "Copied. Run it in any terminal; this row updates itself.",
        .installed_sign_in_next => if (long) "Installed. Go back and choose Sign in next." else "Installed. Sign in next.",
        .still_signed_out => if (long) "Still not signed in. Go back and try Sign in again, or run the command yourself." else "Still not signed in. Try Sign in again.",
        .not_on_path => if (long) "Installed, but not found on PATH. Open a new shell or restart Verde, or see the setup guide." else "Not on PATH yet. Open a new shell or see the guide.",
        // Same guidance as a row found needing Node.js on launch.
        .needs_node => provider_setup.NEEDS_NODE_GUIDANCE,
        .unverified => if (long) "Finished, but sign-in could not be confirmed. Check again, or try Sign in again." else "Sign-in could not be confirmed. Check again.",
        .signed_in_unverified => if (long) "Signed in. This runtime version can't confirm accounts, so Verde trusts the sign-in." else "Signed in this session. The runtime can't confirm accounts.",
    };
}

fn noteWarns(row_note: provider_setup.RowNote) bool {
    return switch (row_note) {
        .failed, .still_signed_out, .not_on_path, .needs_node, .unverified => true,
        else => false,
    };
}

fn noteColor(row_note: provider_setup.RowNote) [4]f32 {
    if (row_note == .signed_in_unverified) return theme.success();
    return if (noteWarns(row_note)) theme.COLOR_YELLOW else theme.COLOR_TEXT_MUTED;
}

// One provider row on "Which AI do you use?": calm name, optional status line,
// and one "Set up" button when supported and not yet ready. No shell commands
// and no red warnings for providers that simply aren't installed yet.
fn renderRow(state: *runtime.AppState, rect: palette.Rect, index: usize, provider: Provider, snapshot: Snapshot, clip: palette.Rect) void {
    const readiness = snapshot.forProvider(provider);
    const remote_state = provider_setup.remoteRowState(state, provider);
    const local_target = state.settings_controller.provider_setup.target_profile_id == null;
    const supported = !local_target or provider_setup.isSupportedOnCurrentSystem(provider);
    const highlighted = state.settings_controller.provider_onboarding_highlight == provider;
    const stroke = crispStroke(1.0);
    const border = if (highlighted) theme.accent() else theme.withAlpha(theme.COLOR_PANEL_MUTED, 190);
    state.palette_overlay_batch.panelClipped(state.allocator, snapRect(rect), paletteColor(theme.sink(theme.COLOR_PANEL_ALT, 0.025)), paletteColor(border), theme.scaledUi(ROW_RADIUS_UI), stroke, clip) catch {};

    const ready = readiness == .ready or remote_state == .signed_in_this_session;
    const dot_color = if (ready) theme.success() else theme.withAlpha(theme.COLOR_TEXT_MUTED, 150);

    const subtitle: ?[]const u8 = if (ready)
        null
    else if (!supported)
        "Not available on this system yet."
    else if (readiness == .signed_out)
        "Sign in to finish setting up."
    else
        null;

    const title_size = theme.scaledUi(15.0);
    const title_h = title_size * 1.25;
    const sub_size = theme.scaledUi(12.0);
    const sub_h = sub_size * 1.25;
    const block_h = if (subtitle != null) title_h + theme.scaledUi(2.0) + sub_h else title_h;
    const top = (rect.h - block_h) * 0.5;

    const dot = theme.scaledUi(8.0);
    const dot_rect: palette.Rect = .{ .x = rect.x + theme.scaledUi(14.0), .y = rect.y + top + (title_h - dot) * 0.5, .w = dot, .h = dot };
    state.palette_overlay_batch.roundedRectClipped(state.allocator, dot_rect, paletteColor(dot_color), dot * 0.5, clip) catch {};

    const text_x = rect.x + theme.scaledUi(TEXT_INSET_UI);
    const label = rowActionLabel(state, provider, readiness);
    const action_rect = actionRect(rect);
    const right_edge = if (label != null) action_rect.x - theme.scaledUi(12.0) else rect.x + rect.w - theme.scaledUi(14.0);
    const text_clip = rectIntersection(.{ .x = text_x, .y = rect.y, .w = @max(right_edge - text_x, 0.0), .h = rect.h }, clip);

    const title = provider_setup.setupListName(provider);
    const title_w = text_measure.textWidth(TEXT_ROLE, title_size, title);
    queueRoleText(state, .{ .x = text_x, .y = rect.y + top, .w = title_w + theme.scaledUi(2.0), .h = title_h }, title, theme.COLOR_WHITE, title_size, TEXT_ROLE, text_clip);

    if (ready) {
        const ready_label = "Ready";
        const ready_size = theme.scaledUi(12.5);
        const ready_w = text_measure.textWidth(TEXT_ROLE, ready_size, ready_label);
        queueRoleText(state, .{
            .x = rect.x + rect.w - theme.scaledUi(16.0) - ready_w,
            .y = rect.y + (rect.h - ready_size * 1.25) * 0.5,
            .w = ready_w + theme.scaledUi(2.0),
            .h = ready_size * 1.25,
        }, ready_label, theme.success(), ready_size, TEXT_ROLE, clip);
    }

    if (subtitle) |sub| {
        _ = drawSelectable(state, .row_step, index, .{ .x = text_x, .y = rect.y + top + title_h + theme.scaledUi(2.0), .w = @max(right_edge - text_x, 0.0), .h = 0.0 }, sub, theme.COLOR_TEXT_SUBTLE, sub_size, TEXT_ROLE, clip, 1);
    }

    if (label) |text| drawButton(state, action_rect, text, if (actionAccented(snapshot, provider)) theme.accent() else theme.COLOR_PANEL_MUTED, clip);
}

/// Accent fill when installed and only waiting for sign-in; calm muted fill otherwise.
fn actionAccented(snapshot: Snapshot, provider: Provider) bool {
    return snapshot.forProvider(provider) == .signed_out;
}

// Thin thumb on the list's right edge so it reads as scrollable.
fn renderScrollbar(state: *runtime.AppState, layout: ProviderLayout, scroll_y: f32) void {
    const track_h = layout.list.h;
    const content_h = track_h + layout.max_scroll_y;
    const thumb_h = @max(track_h * track_h / content_h, theme.scaledUi(24.0));
    const thumb_y = layout.list.y + (track_h - thumb_h) * (scroll_y / layout.max_scroll_y);
    const w = theme.scaledUi(4.0);
    state.palette_overlay_batch.roundedRect(state.allocator, .{ .x = layout.list.x + layout.list.w + theme.scaledUi(7.0), .y = thumb_y, .w = w, .h = thumb_h }, paletteColor(theme.withAlpha(theme.COLOR_TEXT_SUBTLE, 120)), w * 0.5) catch {};
}

// Renders the MCP opt-in: what Verde's tools add, and the choice.
fn renderMcp(state: *runtime.AppState, width: f32, height: f32) void {
    const modal = mcpRect(state, width, height);
    drawChrome(state, width, height, modal);
    const pad = theme.scaledUi(PAD_UI);
    const content_w = modal.w - pad * 2.0;
    var y = modal.y + pad;

    queueRoleText(state, .{ .x = modal.x + pad, .y = y, .w = content_w, .h = theme.scaledUi(28.0) }, "Make Verde work better with your agents", theme.COLOR_WHITE, theme.scaledUi(22.0), TEXT_ROLE, modal);
    drawStepBadge(state, modal, 2);
    y += theme.scaledUi(36.0);
    _ = drawSelectable(state, .mcp_description, 0, .{ .x = modal.x + pad, .y = y, .w = content_w, .h = 0.0 }, "Enable Verde's MCP tools for agents you start in terminal panes or use through Verde.", theme.COLOR_TEXT_SUBTLE, theme.scaledUi(13.5), TEXT_ROLE, modal, 2);
    y += theme.scaledUi(54.0);

    const benefits = [_][2][]const u8{
        .{ "Test apps", "Inspect and interact with Verde's embedded browser." },
        .{ "Work with processes", "Start configured services and read their logs." },
        .{ "Understand the workspace", "Use the current Verde workspace and its panes automatically." },
    };
    const benefit_h = theme.scaledUi(52.0);
    const benefit_gap = theme.scaledUi(7.0);
    for (benefits, 0..) |benefit, index| {
        renderBenefitRow(state, .{ .x = modal.x + pad, .y = y, .w = content_w, .h = benefit_h }, index, benefit[0], benefit[1], modal);
        y += benefit_h + benefit_gap;
    }
    y += theme.scaledUi(16.0) - benefit_gap;
    y += drawSelectable(state, .mcp_note, 0, .{ .x = modal.x + pad, .y = y, .w = content_w, .h = 0.0 }, "Updates detected providers' user settings and preserves existing servers. Remove it any time in Settings.", theme.COLOR_TEXT_SUBTLE, theme.scaledUi(12.0), TEXT_ROLE, modal, 2);
    if (codexDetected(state)) {
        _ = drawSelectable(state, .mcp_note, 1, .{ .x = modal.x + pad, .y = y + theme.scaledUi(4.0), .w = content_w, .h = 0.0 }, MCP_CODEX_NOTE, theme.COLOR_TEXT_SUBTLE, theme.scaledUi(12.0), TEXT_ROLE, modal, 1);
    }

    const footer = mcpFooter(modal);
    drawButton(state, footer.not_now, "Not now", theme.COLOR_PANEL_ALT, null);
    drawButton(state, footer.enable, "Enable Verde tools", theme.accent(), null);
}

// Renders the macOS folder step: why, one row per protected folder with its
// answer, the Full Disk Access alternative, and Skip / Allow all.
fn renderFolder(state: *runtime.AppState, width: f32, height: f32) void {
    const layout = folderLayout(folderRect(width, height));
    const modal = layout.modal;
    drawChrome(state, width, height, modal);
    const pad = theme.scaledUi(PAD_UI);
    const content_w = modal.w - pad * 2.0;
    const y = modal.y + pad;

    queueRoleText(state, .{ .x = modal.x + pad, .y = y, .w = content_w, .h = theme.scaledUi(28.0) }, "Let Verde open your project folders", theme.COLOR_WHITE, theme.scaledUi(22.0), TEXT_ROLE, modal);
    drawStepBadge(state, modal, 3);
    _ = drawSelectable(state, .folder_description, 0, .{ .x = modal.x + pad, .y = y + theme.scaledUi(36.0), .w = content_w, .h = 0.0 }, "macOS asks once before an app opens Documents, Desktop, or Downloads. Answer now, so agents and your other devices are never stuck behind a prompt on this Mac that nobody is there to click.", theme.COLOR_TEXT_SUBTLE, theme.scaledUi(13.5), TEXT_ROLE, modal, 3);

    for (folder_access.FOLDERS, 0..) |folder, index| {
        renderFolderRow(state, folderRowRect(layout, index), index, folder, modal);
    }

    _ = drawSelectable(state, .folder_note, 0, .{ .x = modal.x + pad, .y = layout.note_y, .w = content_w, .h = 0.0 }, "Rather never see these prompts? Turn on Full Disk Access for Verde in System Settings.", theme.COLOR_TEXT_SUBTLE, theme.scaledUi(12.0), TEXT_ROLE, modal, 2);
    drawButton(state, layout.full_disk, "Open Full Disk Access", theme.COLOR_PANEL_ALT, null);

    drawButton(state, layout.skip, "Skip", theme.COLOR_PANEL_ALT, null);
    drawButton(state, layout.primary, folderPrimaryLabel(), theme.accent(), null);
}

// One protected folder: status dot, name and path, its answer, and the
// Allow / Open Settings button when there is something to do.
fn drawStepBadge(state: *runtime.AppState, modal: palette.Rect, step: u8) void {
    const total: u8 = if (@import("builtin").os.tag == .macos) 3 else 2;
    if (step > total) return;
    var buf: [24]u8 = undefined;
    const text = std.fmt.bufPrint(&buf, "Step {d} of {d}", .{ step, total }) catch return;
    const font = theme.scaledUi(12.0);
    const pad = theme.scaledUi(PAD_UI);
    const w = text_measure.textWidth(TEXT_ROLE, font, text);
    queueRoleText(state, .{
        .x = modal.x + modal.w - pad - w,
        .y = modal.y + pad + theme.scaledUi(6.0),
        .w = w + 1.0,
        .h = font * 1.35,
    }, text, theme.COLOR_TEXT_SUBTLE, font, TEXT_ROLE, modal);
}

fn renderFolderRow(state: *runtime.AppState, rect: palette.Rect, index: usize, folder: folder_access.Folder, clip: palette.Rect) void {
    const status = folder_access.status(folder);
    const status_color = folderStatusColor(status);
    state.palette_overlay_batch.panel(state.allocator, snapRect(rect), paletteColor(theme.sink(theme.COLOR_PANEL_ALT, 0.025)), paletteColor(theme.withAlpha(theme.COLOR_PANEL_MUTED, 190)), theme.scaledUi(ROW_RADIUS_UI), crispStroke(1.0)) catch {};
    const top = theme.scaledUi(8.0);
    const dot = theme.scaledUi(8.0);
    state.palette_overlay_batch.roundedRect(state.allocator, .{ .x = rect.x + theme.scaledUi(14.0), .y = rect.y + top + (theme.scaledUi(20.0) - dot) * 0.5, .w = dot, .h = dot }, paletteColor(status_color), dot * 0.5) catch {};

    const text_x = rect.x + theme.scaledUi(TEXT_INSET_UI);
    const label = folderActionLabel(status);
    const action = folderActionRect(rect);
    const right_edge = if (label != null) action.x - theme.scaledUi(12.0) else rect.x + rect.w - theme.scaledUi(12.0);
    const text_clip = rectIntersection(.{ .x = text_x, .y = rect.y, .w = @max(right_edge - text_x, 0.0), .h = rect.h }, clip);
    // "Documents  ~/Documents" on the first line, the answer below.
    const title_size = theme.scaledUi(14.5);
    const title_w = text_measure.textWidth(TEXT_ROLE, title_size, folder.label());
    queueRoleText(state, .{ .x = text_x, .y = rect.y + top, .w = title_w + theme.scaledUi(2.0), .h = title_size * 1.25 }, folder.label(), theme.COLOR_WHITE, title_size, TEXT_ROLE, text_clip);
    const path_size = theme.scaledUi(12.0);
    const path_x = text_x + title_w + theme.scaledUi(10.0);
    queueRoleText(state, .{ .x = path_x, .y = rect.y + top + theme.scaledUi(1.5), .w = @max(right_edge - path_x, 0.0), .h = path_size * 1.25 }, folder.displayPath(), theme.COLOR_TEXT_MUTED, path_size, TEXT_ROLE, text_clip);
    _ = drawSelectable(state, .folder_row_status, index, .{ .x = text_x, .y = rect.y + top + theme.scaledUi(21.0), .w = @max(right_edge - text_x, 0.0), .h = 0.0 }, folderStatusText(status), status_color, theme.scaledUi(12.0), TEXT_ROLE, clip, 1);

    if (label) |text| drawButton(state, action, text, if (status == .unknown) theme.accent() else theme.COLOR_PANEL_ALT, null);
}

// One capability included with Verde's MCP server: a plain bulleted line
// pair, no card, so it reads as information rather than a control.
fn renderBenefitRow(state: *runtime.AppState, rect: palette.Rect, index: usize, title: []const u8, detail: []const u8, clip: palette.Rect) void {
    const dot = theme.scaledUi(6.0);
    const title_size = theme.scaledUi(13.5);
    const dot_rect: palette.Rect = .{ .x = rect.x + theme.scaledUi(4.0), .y = rect.y + theme.scaledUi(7.0) + (title_size * 1.25 - dot) * 0.5, .w = dot, .h = dot };
    state.palette_overlay_batch.roundedRect(state.allocator, dot_rect, paletteColor(theme.accent()), dot * 0.5) catch {};
    const text_x = rect.x + theme.scaledUi(20.0);
    const text_w = rect.w - theme.scaledUi(20.0);
    _ = drawSelectable(state, .mcp_benefit_title, index, .{ .x = text_x, .y = rect.y + theme.scaledUi(7.0), .w = text_w, .h = 0.0 }, title, theme.COLOR_WHITE, title_size, TEXT_ROLE, clip, 1);
    _ = drawSelectable(state, .mcp_benefit_detail, index, .{ .x = text_x, .y = rect.y + theme.scaledUi(27.0), .w = text_w, .h = 0.0 }, detail, theme.raise(theme.COLOR_TEXT_SUBTLE, 0.1), theme.scaledUi(12.5), TEXT_ROLE, clip, 1);
}

// ---- drawing helpers ----------------------------------------------------------

fn drawChrome(state: *runtime.AppState, width: f32, height: f32, modal: palette.Rect) void {
    state.palette_overlay_batch.roundedRect(state.allocator, .{ .x = 0.0, .y = 0.0, .w = width, .h = height }, paletteColor(theme.scrim(0.68)), 0.0) catch {};
    state.palette_overlay_batch.panel(state.allocator, snapRect(modal), paletteColor(theme.COLOR_PANEL), paletteColor(theme.withAlpha(theme.borderMuted(), 110)), theme.scaledUi(12.0), crispStroke(1.0)) catch {};
}

/// Dialog button: one panel command (fill + border) and a measured label,
/// optionally clipped to the scrolling list band.
fn drawButton(state: *runtime.AppState, rect: palette.Rect, label: []const u8, color: [4]f32, clip: ?palette.Rect) void {
    const visible = if (clip) |band| rectIntersection(rect, band) else rect;
    if (visible.w <= 0.0 or visible.h <= 0.0) return;
    const hovered = pointInRect(state.transcript_controller.palette_mouse_x, state.transcript_controller.palette_mouse_y, visible);
    const fill = if (hovered) theme.raise(color, 0.055) else color;
    const border = if (hovered) theme.raise(color, 0.14) else theme.raise(color, 0.06);
    const radius = theme.scaledUi(7.0);
    if (clip) |band| {
        state.palette_overlay_batch.panelClipped(state.allocator, snapRect(rect), paletteColor(fill), paletteColor(border), radius, crispStroke(1.0), band) catch {};
    } else {
        state.palette_overlay_batch.panel(state.allocator, snapRect(rect), paletteColor(fill), paletteColor(border), radius, crispStroke(1.0)) catch {};
    }
    const font_size = theme.scaledUi(14.0);
    const text_w = @min(text_measure.textWidth(TEXT_ROLE, font_size, label), rect.w - theme.scaledUi(8.0));
    queueRoleText(state, .{
        .x = rect.x + (rect.w - text_w) * 0.5,
        .y = rect.y + (rect.h - font_size * 1.25) * 0.5,
        .w = text_w + theme.scaledUi(2.0),
        .h = font_size * 1.25,
    }, label, theme.foregroundOn(fill), font_size, TEXT_ROLE, visible);
}

fn queueRoleText(state: *runtime.AppState, rect: palette.Rect, value: []const u8, color: [4]f32, font_size: f32, role: palette.FontRole, clip: ?palette.Rect) void {
    const stable = state.palette_frame_text_arena.allocator().dupe(u8, value) catch return;
    state.palette_overlay_batch.fixedRoleText(
        state.allocator,
        rect,
        stable,
        paletteColor(color),
        font_size,
        role,
        null,
        clip,
        .{},
        // No fixed glyph cell: a positive width makes `.mono` text draw on a
        // `font_size * 0.55` grid wider than the face's real advances, so it
        // overran the measured command pill. Natural advances match
        // `text_measure`, which every layout, hit test, and highlight uses.
        0.0,
        font_size * 1.25,
        false,
    ) catch |err| {
        runtime.log.warn("failed to queue onboarding text: {s}", .{@errorName(err)});
    };
}

/// Whole-device-pixel stroke for crisp chrome (Palette rules).
fn crispStroke(width_ui: f32) f32 {
    return @max(@round(theme.scaledUi(width_ui)), 1.0);
}

fn snapRect(rect: palette.Rect) palette.Rect {
    const left = @round(rect.x);
    const top = @round(rect.y);
    return .{ .x = left, .y = top, .w = @round(rect.x + rect.w) - left, .h = @round(rect.y + rect.h) - top };
}

fn rectIntersection(a: palette.Rect, b: palette.Rect) palette.Rect {
    const x0 = @max(a.x, b.x);
    const y0 = @max(a.y, b.y);
    const x1 = @min(a.x + a.w, b.x + b.w);
    const y1 = @min(a.y + a.h, b.y + b.h);
    return .{ .x = x0, .y = y0, .w = @max(x1 - x0, 0.0), .h = @max(y1 - y0, 0.0) };
}

fn pointInRect(x: f32, y: f32, rect: palette.Rect) bool {
    return rect.w > 0.0 and rect.h > 0.0 and x >= rect.x and y >= rect.y and x <= rect.x + rect.w and y <= rect.y + rect.h;
}

fn paletteColor(value: [4]f32) palette.Color {
    return .{ .r = value[0], .g = value[1], .b = value[2], .a = value[3] };
}

// ---- tests ------------------------------------------------------------------

test "provider rows cover every provider with an installer, Muse included" {
    for (PROVIDERS) |provider| {
        try std.testing.expect(provider_setup.command(provider, false) != null);
    }
    try std.testing.expect(std.mem.indexOfScalar(Provider, &PROVIDERS, .muse) != null);
    try std.testing.expect(std.mem.indexOfScalar(Provider, &PROVIDERS, .fx) != null);
}

test "folder dialog keeps rows, Full Disk Access, and footer apart" {
    theme.applyTheme(1.0);
    for ([_][2]f32{ .{ 1280.0, 900.0 }, .{ 1024.0, 640.0 }, .{ 2560.0, 1440.0 } }) |size| {
        const layout = folderLayout(folderRect(size[0], size[1]));
        const last_row = folderRowRect(layout, folder_access.FOLDERS.len - 1);
        try std.testing.expect(last_row.y + last_row.h <= layout.note_y);
        try std.testing.expect(layout.full_disk.y + layout.full_disk.h < layout.skip.y);
        try std.testing.expect(layout.skip.x + layout.skip.w < layout.primary.x);
        try std.testing.expect(layout.primary.x + layout.primary.w <= layout.modal.x + layout.modal.w);
        const action = folderActionRect(folderRowRect(layout, 0));
        try std.testing.expect(action.x > layout.rows.x and action.x + action.w < layout.rows.x + layout.rows.w);
    }
}

test "folder rows offer Allow until asked and Settings once denied" {
    try std.testing.expectEqualStrings("Allow", folderActionLabel(.unknown).?);
    try std.testing.expectEqualStrings("Open Settings", folderActionLabel(.denied).?);
    try std.testing.expect(folderActionLabel(.checking) == null);
    try std.testing.expect(folderActionLabel(.granted) == null);
    try std.testing.expect(folderActionLabel(.missing) == null);
}

test "Back never sits where Not now was" {
    theme.applyTheme(1.0);
    const layout = providerLayout(1280.0, 900.0, PROVIDERS.len);
    const footer = providerFooter(layout);
    try std.testing.expect(footer.back.x > footer.close.x + footer.close.w);
    try std.testing.expect(footer.back.x + footer.back.w < footer.check.x);
}

test "Tab order follows rows, then the footer, and wraps" {
    resetInput();
    focus_stop_count = 0;
    recordStop(.provider_onboarding_copy, 0, .{ .x = 0, .y = 0, .w = 10, .h = 10 }, .{ .x = 0, .y = 0, .w = 100, .h = 100 });
    recordStop(.provider_onboarding_action, 0, .{ .x = 20, .y = 0, .w = 10, .h = 10 }, .{ .x = 0, .y = 0, .w = 100, .h = 100 });
    recordStop(.provider_onboarding_action, 1, .{ .x = 20, .y = 20, .w = 10, .h = 10 }, .{ .x = 0, .y = 0, .w = 100, .h = 100 });
    recordStop(.provider_onboarding_close, 0, .{ .x = 0, .y = 120, .w = 10, .h = 10 }, null);
    try std.testing.expect(focusedStopIndex() == null);
    keyboard_focus = .{ .action = .provider_onboarding_action, .index = 1 };
    try std.testing.expectEqual(@as(?usize, 2), focusedStopIndex());
    keyboard_focus = .{ .action = .provider_onboarding_close, .index = 0 };
    // Identity survives the list changing between frames.
    focus_stop_count = 0;
    recordStop(.provider_onboarding_close, 0, .{ .x = 0, .y = 120, .w = 10, .h = 10 }, null);
    try std.testing.expectEqual(@as(?usize, 0), focusedStopIndex());
    resetInput();
    focus_stop_count = 0;
}

test "selection copies across lines, joining wrapped lines and splitting blocks" {
    resetInput();
    text_line_count = 0;
    const lines = [_]struct { block: u32, text: []const u8 }{
        .{ .block = blockId(.mcp_description, 0), .text = "Enable Verde's MCP " },
        .{ .block = blockId(.mcp_description, 0), .text = "tools." },
        .{ .block = blockId(.mcp_note, 0), .text = "Remove it any time." },
    };
    for (lines, 0..) |line, n| {
        const entry = &text_lines[text_line_count];
        entry.* = .{ .id = (line.block << 8) | @as(u32, @intCast(n)), .block = line.block, .x = 0, .y = @floatFromInt(n * 20), .h = 18, .font = 12, .role = .ui, .clip = .{ .x = 0, .y = 0, .w = 500, .h = 500 }, .len = line.text.len, .bytes = undefined };
        @memcpy(entry.bytes[0..line.text.len], line.text);
        text_line_count += 1;
    }
    sel_anchor = .{ .id = text_lines[0].id, .offset = 7 };
    sel_focus = .{ .id = text_lines[2].id, .offset = 6 };
    const copied = (try selectedTextAlloc(std.testing.allocator)).?;
    defer std.testing.allocator.free(copied);
    try std.testing.expectEqualStrings("Verde's MCP tools.\nRemove", copied);
    // A collapsed caret is not a selection.
    sel_focus = sel_anchor;
    try std.testing.expect(selectionRange() == null);
    resetInput();
    text_line_count = 0;
}

test "Enter with no focus after provider setup finishes runs setup primary action" {
    const storage_mod = @import("../state/storage.zig");
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPath(std.testing.io, &path_buf);
    var storage = try storage_mod.Storage.initWithPrefPath(allocator, path_buf[0..path_len]);
    defer storage.deinit();
    var state = try runtime.AppState.init(allocator, &storage, @import("../app/config.zig").AppConfig{}, .{ .gl_texture_uploads_enabled = false, .browser_textures_enabled = false });
    defer {
        resetInput();
        focus_stop_count = 0;
        state.lifecycle.clearDirty();
        state.deinit();
    }

    resetInput();
    focus_stop_count = 0;
    state.settings_controller.provider_onboarding_visible = true;
    const dock = try allocator.create(@import("../terminal/terminal.zig").Dock);
    dock.* = .{};
    state.settings_controller.provider_setup.dock = dock;
    state.settings_controller.provider_setup.provider = .codex;
    state.settings_controller.provider_setup.mode = .update;
    state.settings_controller.provider_setup.status = .succeeded;
    state.provider_controller.readiness.snapshot.setForProvider(.codex, .ready);
    try std.testing.expectEqual(provider_setup.Primary.done, provider_setup.primaryAction(&state));
    try std.testing.expect(keyboard_focus == null);

    const enter: palette.event.KeyEvent = .{ .key = .@"return" };
    try std.testing.expect(handleFocusKeyDown(&state, &enter));
    // Primary action `.done` finishes the setup flow (closing the setup sub-view).
    try std.testing.expect(!state.settings_controller.provider_setup.visible());
}

test "onboarding provider list shows top four then More, without Check again or setup guide" {
    const storage_mod = @import("../state/storage.zig");
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPath(std.testing.io, &path_buf);
    var storage = try storage_mod.Storage.initWithPrefPath(allocator, path_buf[0..path_len]);
    defer storage.deinit();
    var state = try runtime.AppState.init(allocator, &storage, @import("../app/config.zig").AppConfig{}, .{ .gl_texture_uploads_enabled = false, .browser_textures_enabled = false });
    defer {
        resetInput();
        focus_stop_count = 0;
        state.lifecycle.clearDirty();
        state.deinit();
    }

    // Exact order required by the spec.
    try std.testing.expectEqualSlices(Provider, &.{ .claude, .codex, .antigravity, .cursor }, &PRIMARY_PROVIDERS);
    try std.testing.expectEqualSlices(Provider, &.{ .opencode, .grok, .muse, .pi, .fx }, &MORE_PROVIDERS);

    theme.applyTheme(1.0);
    resetInput();
    state.settings_controller.provider_onboarding_visible = true;
    for (PROVIDERS) |provider| state.provider_controller.readiness.snapshot.setForProvider(provider, .missing);

    // Collapsed by default: 4 primary rows + More toggle + Not now = 6 focus stops,
    // and no scrollbar needed at standard window height.
    layoutPass(&state, 1280.0, 900.0, noQueue);
    try std.testing.expectEqual(@as(f32, 0.0), state.settings_controller.provider_onboarding_max_scroll_y);
    try std.testing.expectEqual(@as(usize, 6), focus_stop_count);
    for (focus_stops[0..focus_stop_count]) |stop| {
        try std.testing.expect(stop.action != .provider_onboarding_copy);
        try std.testing.expect(stop.action != .provider_onboarding_recheck);
    }

    // Expanding More reveals all 9 rows in one piece (no "Fewer" button) + Not now = 10 focus stops.
    clickHit(&state, .provider_onboarding_open_guide, SUB_MORE_TOGGLE);
    layoutPass(&state, 1280.0, 900.0, noQueue);
    try std.testing.expect(state.settings_controller.provider_setup.more_expanded);
    try std.testing.expectEqual(@as(usize, 10), focus_stop_count);
    try std.testing.expect(stopIndexFor(.provider_onboarding_open_guide, SUB_MORE_TOGGLE) == null);
}

test "onboarding screens drive choosing, sign-in extras, code field, details, cancel, and retry via fake engine" {
    const storage_mod = @import("../state/storage.zig");
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPath(std.testing.io, &path_buf);
    var storage = try storage_mod.Storage.initWithPrefPath(allocator, path_buf[0..path_len]);
    defer storage.deinit();
    var state = try runtime.AppState.init(allocator, &storage, @import("../app/config.zig").AppConfig{}, .{ .gl_texture_uploads_enabled = false, .browser_textures_enabled = false });
    defer {
        wipeCodeField(allocator);
        resetInput();
        focus_stop_count = 0;
        text_line_count = 0;
        state.lifecycle.clearDirty();
        state.deinit();
    }

    const FakeEngine = struct {
        const Self = @This();
        snap: provider_setup.EngineSnapshot = .{ .provider = .pi, .phase = .preparing },
        details_text: []const u8 = "line one\nline two",
        chosen: ?[]const u8 = null,
        submitted_len: usize = 0,
        reopens: usize = 0,
        cancels: usize = 0,
        starts: usize = 0,

        fn handle(self: *Self) provider_setup.EngineHandle {
            return .{
                .ctx = self,
                .vtable = &.{
                    .start = struct {
                        fn f(raw: *anyopaque, provider: Provider) void {
                            const s: *Self = @ptrCast(@alignCast(raw));
                            s.starts += 1;
                            s.snap = .{ .provider = provider, .phase = .preparing };
                        }
                    }.f,
                    .snapshot = struct {
                        fn f(raw: *anyopaque, arena: std.mem.Allocator) anyerror!provider_setup.EngineSnapshot {
                            const s: *Self = @ptrCast(@alignCast(raw));
                            var out = s.snap;
                            if (s.snap.choices.len > 0) {
                                const copied = try arena.alloc(provider_setup.EngineChoice, s.snap.choices.len);
                                for (s.snap.choices, copied) |c, *dst| {
                                    dst.* = .{ .id = try arena.dupe(u8, c.id), .label = try arena.dupe(u8, c.label) };
                                }
                                out.choices = copied;
                            }
                            if (s.snap.user_code) |code| out.user_code = try arena.dupe(u8, code);
                            return out;
                        }
                    }.f,
                    .choose = struct {
                        fn f(raw: *anyopaque, id: []const u8) void {
                            const s: *Self = @ptrCast(@alignCast(raw));
                            s.chosen = id;
                            s.snap.phase = .waiting_for_sign_in;
                            s.snap.choices = &.{};
                            s.snap.can_reopen_page = true;
                            s.snap.code_prompt = .sometimes;
                            s.snap.user_code = "WXYZ-9876";
                        }
                    }.f,
                    .submit_code = struct {
                        fn f(raw: *anyopaque, code: []const u8) void {
                            const s: *Self = @ptrCast(@alignCast(raw));
                            s.submitted_len = code.len;
                            s.snap.code_prompt = .never;
                            s.snap.phase = .checking;
                        }
                    }.f,
                    .reopen_page = struct {
                        fn f(raw: *anyopaque) void {
                            const s: *Self = @ptrCast(@alignCast(raw));
                            s.reopens += 1;
                        }
                    }.f,
                    .cancel = struct {
                        fn f(raw: *anyopaque) void {
                            const s: *Self = @ptrCast(@alignCast(raw));
                            s.cancels += 1;
                            s.snap.phase = .cancelled;
                        }
                    }.f,
                    .details = struct {
                        fn f(raw: *anyopaque, arena: std.mem.Allocator) anyerror![]const u8 {
                            const s: *Self = @ptrCast(@alignCast(raw));
                            return arena.dupe(u8, s.details_text);
                        }
                    }.f,
                },
            };
        }
    };

    theme.applyTheme(1.0);
    resetInput();
    var fake: FakeEngine = .{};
    state.settings_controller.provider_setup.setEngineForTesting(allocator, fake.handle());
    state.settings_controller.provider_onboarding_visible = true;

    // Clicking "Set up" on any row starts the shared engine flow.
    clickHit(&state, .provider_onboarding_action, 0);
    try std.testing.expectEqual(@as(usize, 1), fake.starts);
    try std.testing.expect(state.settings_controller.provider_setup.engine_active);

    // Choosing screen renders choice stops and clicking picks the choice.
    const choices = [_]provider_setup.EngineChoice{
        .{ .id = "first", .label = "Account A" },
        .{ .id = "second", .label = "Account B" },
    };
    fake.snap = .{ .provider = .claude, .phase = .choosing, .choices = &choices };
    provider_setup.poll(&state, 100);
    render(&state, 1280.0, 900.0);
    try std.testing.expect(stopIndexFor(.provider_onboarding_open_guide, SUB_CHOICE_BASE) != null);
    try std.testing.expect(stopIndexFor(.provider_onboarding_open_guide, SUB_CHOICE_BASE + 1) != null);
    clickHit(&state, .provider_onboarding_open_guide, SUB_CHOICE_BASE + 1);
    try std.testing.expectEqualStrings("second", fake.chosen.?);

    // `.never` hides both the button and the paste field.
    fake.snap.code_prompt = .never;
    provider_setup.poll(&state, 150);
    render(&state, 1280.0, 900.0);
    try std.testing.expect(stopIndexFor(.provider_onboarding_open_guide, SUB_REVEAL_CODE_FIELD) == null);
    try std.testing.expect(stopIndexFor(.provider_onboarding_open_guide, SUB_CODE_FIELD) == null);

    // `.always` shows the paste field immediately without an extra button.
    fake.snap.code_prompt = .always;
    provider_setup.poll(&state, 160);
    render(&state, 1280.0, 900.0);
    try std.testing.expect(stopIndexFor(.provider_onboarding_open_guide, SUB_REVEAL_CODE_FIELD) == null);
    try std.testing.expect(stopIndexFor(.provider_onboarding_open_guide, SUB_CODE_FIELD) != null);
    try std.testing.expect(stopIndexFor(.provider_onboarding_open_guide, SUB_SUBMIT_CODE) != null);

    // `.sometimes` hides the code input behind "I have a code" until clicked.
    fake.snap.code_prompt = .sometimes;
    provider_setup.poll(&state, 170);
    render(&state, 1280.0, 900.0);
    try std.testing.expect(stopIndexFor(.provider_onboarding_open_guide, SUB_REOPEN_PAGE) != null);
    try std.testing.expect(stopIndexFor(.provider_onboarding_open_guide, SUB_COPY_USER_CODE) != null);
    try std.testing.expect(stopIndexFor(.provider_onboarding_open_guide, SUB_REVEAL_CODE_FIELD) != null);
    try std.testing.expect(stopIndexFor(.provider_onboarding_open_guide, SUB_CODE_FIELD) == null);

    // Clicking "I have a code" reveals and focuses the input with I-beam cursor.
    clickHit(&state, .provider_onboarding_open_guide, SUB_REVEAL_CODE_FIELD);
    render(&state, 1280.0, 900.0);
    try std.testing.expect(stopIndexFor(.provider_onboarding_open_guide, SUB_CODE_FIELD) != null);
    try std.testing.expect(stopIndexFor(.provider_onboarding_open_guide, SUB_SUBMIT_CODE) != null);
    try std.testing.expect(wantsTextInput(&state));
    try std.testing.expectEqual(
        @as(?palette.platform.CursorShape, .text),
        systemCursorAt(&state, code_field_rect.x + 10.0, code_field_rect.y + 10.0),
    );

    // Reopen page works; typing into code field and pressing Enter submits and wipes field.
    clickHit(&state, .provider_onboarding_open_guide, SUB_REOPEN_PAGE);
    try std.testing.expectEqual(@as(usize, 1), fake.reopens);
    clickHit(&state, .provider_onboarding_open_guide, SUB_CODE_FIELD);
    try std.testing.expect(handleTextInput(&state, "demo-auth-code"));
    try std.testing.expectEqualStrings("demo-auth-code", code_field.value());
    const enter: palette.event.KeyEvent = .{ .key = .@"return" };
    try std.testing.expect(handleKeyDown(&state, &enter));
    try std.testing.expectEqual(@as(usize, "demo-auth-code".len), fake.submitted_len);
    try std.testing.expectEqual(@as(usize, 0), code_field.value().len);

    // Details toggle exposes selectable technical output.
    clickHit(&state, .provider_onboarding_open_guide, SUB_DETAILS_TOGGLE);
    render(&state, 1280.0, 900.0);
    try std.testing.expect(state.settings_controller.provider_setup.details_open);
    try std.testing.expect(text_line_count >= 3);

    // If setup stops on its own without the user clicking Cancel, stay on screen with Try again + Back.
    fake.snap.phase = .cancelled;
    provider_setup.poll(&state, 200);
    try std.testing.expect(state.settings_controller.provider_setup.engine_active);
    render(&state, 1280.0, 900.0);
    try std.testing.expect(stopIndexFor(.provider_onboarding_recheck, 0) != null);
    try std.testing.expect(stopIndexFor(.provider_onboarding_open_guide, SUB_EXIT_ENGINE) != null);

    // Try again restarts; Escape/Cancel initiated by the user goes straight back to the list.
    clickHit(&state, .provider_onboarding_recheck, 0);
    try std.testing.expectEqual(@as(usize, 2), fake.starts);
    const esc: palette.event.KeyEvent = .{ .key = .escape };
    try std.testing.expect(handleKeyDown(&state, &esc));
    try std.testing.expectEqual(@as(usize, 1), fake.cancels);
    try std.testing.expect(!state.settings_controller.provider_setup.engine_active);
}

test "straight to first chat: new person, existing workspace, empty/non-empty folder, creation failure, and Not now" {
    const storage_mod = @import("../state/storage.zig");
    const provider_controller = @import("../state/provider_controller.zig");
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const ReadyEngine = struct {
        const Self = @This();
        snap: provider_setup.EngineSnapshot = .{ .provider = .claude, .phase = .preparing },

        fn handle(self: *Self) provider_setup.EngineHandle {
            return .{
                .ctx = self,
                .vtable = &.{
                    .deinit = struct {
                        fn f(_: *anyopaque, _: std.mem.Allocator) void {}
                    }.f,
                    .start = struct {
                        fn f(raw: *anyopaque, provider: Provider) void {
                            const s: *Self = @ptrCast(@alignCast(raw));
                            s.snap = .{ .provider = provider, .phase = .preparing };
                        }
                    }.f,
                    .snapshot = struct {
                        fn f(raw: *anyopaque, _: std.mem.Allocator) anyerror!provider_setup.EngineSnapshot {
                            const s: *Self = @ptrCast(@alignCast(raw));
                            return s.snap;
                        }
                    }.f,
                    .choose = struct {
                        fn f(_: *anyopaque, _: []const u8) void {}
                    }.f,
                    .submit_code = struct {
                        fn f(_: *anyopaque, _: []const u8) void {}
                    }.f,
                    .reopen_page = struct {
                        fn f(_: *anyopaque) void {}
                    }.f,
                    .cancel = struct {
                        fn f(raw: *anyopaque) void {
                            const s: *Self = @ptrCast(@alignCast(raw));
                            s.snap.phase = .cancelled;
                        }
                    }.f,
                    .details = struct {
                        fn f(_: *anyopaque, _: std.mem.Allocator) anyerror![]const u8 {
                            return "";
                        }
                    }.f,
                },
            };
        }
    };

    const Harness = struct {
        tmp_pref: std.testing.TmpDir,
        tmp_home: std.testing.TmpDir,
        // `AppState.resolveProjectPath` currently returns `realPathFileAbsoluteAlloc`
        // (`[:0]u8`) coerced to `[]u8`, which trips `SafeAllocator`'s exact-size
        // free check in `createProjectFromPath`. Back the app with an arena on
        // top of `testing.allocator` while `ensureFirstWorkspaceDirAlloc` itself
        // is verified directly under `testing.allocator`.
        arena: std.heap.ArenaAllocator = undefined,
        pref_buf: [std.Io.Dir.max_path_bytes]u8 = undefined,
        home_buf: [std.Io.Dir.max_path_bytes]u8 = undefined,
        home_len: usize = 0,
        storage: storage_mod.Storage = undefined,
        state: runtime.AppState = undefined,
        engine: ReadyEngine = .{},

        fn init(self: *@This()) !void {
            self.tmp_pref = std.testing.tmpDir(.{});
            errdefer self.tmp_pref.cleanup();
            self.tmp_home = std.testing.tmpDir(.{});
            errdefer self.tmp_home.cleanup();
            self.arena = std.heap.ArenaAllocator.init(allocator);
            errdefer self.arena.deinit();
            const app_alloc = self.arena.allocator();
            const pref_len = try self.tmp_pref.dir.realPath(io, &self.pref_buf);
            self.home_len = try self.tmp_home.dir.realPath(io, &self.home_buf);
            self.storage = try storage_mod.Storage.initWithPrefPath(app_alloc, self.pref_buf[0..pref_len]);
            errdefer self.storage.deinit();
            self.state = try runtime.AppState.init(app_alloc, &self.storage, @import("../app/config.zig").AppConfig{}, .{
                .gl_texture_uploads_enabled = false,
                .browser_textures_enabled = false,
            });
            self.state.settings_controller.provider_setup.first_chat_home_override = self.home();
            self.state.settings_controller.provider_setup.skip_background_probes_for_test = true;
            self.state.settings_controller.provider_setup.setEngineForTesting(app_alloc, self.engine.handle());
            self.state.settings_controller.provider_onboarding_visible = true;
        }

        fn home(self: *const @This()) []const u8 {
            return self.home_buf[0..self.home_len];
        }

        fn deinit(self: *@This()) void {
            resetInput();
            focus_stop_count = 0;
            self.state.lifecycle.clearDirty();
            self.state.deinit();
            self.storage.deinit();
            self.arena.deinit();
            self.tmp_home.cleanup();
            self.tmp_pref.cleanup();
        }
    };

    // 1. New person: creates <home>/Verde, opens workspace with the set-up provider
    //    and a working model, focuses the message box, and shows no extra dialogs.
    {
        var h: Harness = undefined;
        try h.init();
        defer h.deinit();

        provider_setup.startEngine(&h.state, .claude);
        h.engine.snap = .{ .provider = .claude, .phase = .ready };
        provider_setup.poll(&h.state, 100);

        try std.testing.expect(!h.state.settings_controller.provider_onboarding_visible);
        try std.testing.expectEqual(@as(usize, 1), h.state.project_controller.projects.items.len);
        const project = &h.state.project_controller.projects.items[0];
        try std.testing.expectEqualStrings("Verde", std.fs.path.basename(project.path));
        try std.testing.expect(std.mem.startsWith(u8, project.path, h.home()));
        try std.testing.expectEqual(@as(usize, 1), project.threads.items.len);
        try std.testing.expectEqual(Provider.claude, project.threads.items[0].provider);
        try std.testing.expectEqualStrings("opus", project.threads.items[0].model_ref.?);
        try std.testing.expect(h.state.composer_controller.composer.focused);
        try std.testing.expect(h.state.composer_controller.focused);

        // If the account's live model list doesn't include "opus", the unstarted
        // first chat switches onto a model the account actually supports.
        const account_models = [_]@import("headless").provider_types.ModelInfo{
            .{ .provider_id = "claude", .provider_name = "Claude", .model_id = "sonnet", .model_name = "Sonnet" },
        };
        try h.state.populateClaudeModelOptions(&account_models);
        provider_controller.normalizeFirstChatModelFromLiveCatalog(&h.state, .claude);
        try std.testing.expectEqualStrings("sonnet", project.threads.items[0].model_ref.?);

        // Simulate a completed readiness check before the first message:
        // MCP and folder-access dialogs stay hidden, and MCP stays unanswered.
        h.state.provider_controller.readiness.status = .completed;
        h.state.provider_controller.readiness.snapshot.claude = .ready;
        h.state.pollProviderReadiness();
        try std.testing.expect(!h.state.settings_controller.mcp_onboarding_visible);
        try std.testing.expect(!h.state.app_config.mcp_onboarding_completed);
        try std.testing.expect(!h.state.settings_controller.folder_access_onboarding_visible);
        try std.testing.expect(!h.state.app_config.folder_access_onboarding_completed);
        try std.testing.expect(!provider_controller.hasSentFirstMessage(&h.state));
        // Startup default re-application keeps the just-set-up provider.
        try std.testing.expectEqual(Provider.claude, project.threads.items[0].provider);
    }

    // 2. Person who already has a workspace: closes dialog and changes nothing.
    {
        var h: Harness = undefined;
        try h.init();
        defer h.deinit();

        try h.tmp_home.dir.createDir(io, "existing-project", .default_dir);
        const existing_path = try std.fs.path.join(allocator, &.{ h.home(), "existing-project" });
        defer allocator.free(existing_path);
        _ = try h.state.createProjectFromPath(existing_path);
        const thread = &h.state.project_controller.projects.items[0].threads.items[0];
        thread.provider = .codex;
        if (thread.model_ref) |old| h.state.allocator.free(old);
        thread.model_ref = try h.state.allocator.dupeSentinel(u8, "gpt-5.5", 0);

        provider_setup.startEngine(&h.state, .claude);
        h.engine.snap = .{ .provider = .claude, .phase = .ready };
        provider_setup.poll(&h.state, 100);

        try std.testing.expect(!h.state.settings_controller.provider_onboarding_visible);
        try std.testing.expectEqual(@as(usize, 1), h.state.project_controller.projects.items.len);
        try std.testing.expectEqualStrings("existing-project", std.fs.path.basename(h.state.project_controller.projects.items[0].path));
        try std.testing.expectEqual(Provider.codex, h.state.project_controller.projects.items[0].threads.items[0].provider);
        try std.testing.expectEqualStrings("gpt-5.5", h.state.project_controller.projects.items[0].threads.items[0].model_ref.?);
        try std.testing.expectError(error.FileNotFound, h.tmp_home.dir.access(io, "Verde", .{}));
    }

    // 3. Existing empty Verde folder: reuses it.
    {
        var h: Harness = undefined;
        try h.init();
        defer h.deinit();

        try h.tmp_home.dir.createDir(io, "Verde", .default_dir);
        provider_setup.startEngine(&h.state, .codex);
        h.engine.snap = .{ .provider = .codex, .phase = .ready };
        provider_setup.poll(&h.state, 100);

        try std.testing.expectEqual(@as(usize, 1), h.state.project_controller.projects.items.len);
        try std.testing.expectEqualStrings("Verde", std.fs.path.basename(h.state.project_controller.projects.items[0].path));
        try std.testing.expectEqual(Provider.codex, h.state.project_controller.projects.items[0].threads.items[0].provider);
        try std.testing.expectError(error.FileNotFound, h.tmp_home.dir.access(io, "Verde-2", .{}));
    }

    // 4. Existing Verde folder with files in it (and macOS case-insensitive `verde`):
    //    picks Verde-2 so the user's folder is untouched.
    {
        var h: Harness = undefined;
        try h.init();
        defer h.deinit();

        try h.tmp_home.dir.createDir(io, "verde", .default_dir);
        try h.tmp_home.dir.writeFile(io, .{ .sub_path = "verde/README.md", .data = "user repo" });
        provider_setup.startEngine(&h.state, .cursor);
        h.engine.snap = .{ .provider = .cursor, .phase = .ready };
        provider_setup.poll(&h.state, 100);

        try std.testing.expectEqual(@as(usize, 1), h.state.project_controller.projects.items.len);
        try std.testing.expectEqualStrings("Verde-2", std.fs.path.basename(h.state.project_controller.projects.items[0].path));
        try std.testing.expectEqual(Provider.cursor, h.state.project_controller.projects.items[0].threads.items[0].provider);
        try h.tmp_home.dir.access(io, "verde/README.md", .{});
    }

    // 5. Folder cannot be created: keeps welcome screen with one plain sentence.
    {
        var h: Harness = undefined;
        try h.init();
        defer h.deinit();

        try h.tmp_home.dir.writeFile(io, .{ .sub_path = "blocked-home", .data = "file" });
        const bad_home = try std.fs.path.join(allocator, &.{ h.home(), "blocked-home" });
        defer allocator.free(bad_home);
        h.state.settings_controller.provider_setup.first_chat_home_override = bad_home;

        provider_setup.startEngine(&h.state, .claude);
        h.engine.snap = .{ .provider = .claude, .phase = .ready };
        provider_setup.poll(&h.state, 100);

        try std.testing.expect(!h.state.settings_controller.provider_onboarding_visible);
        try std.testing.expectEqual(@as(usize, 0), h.state.project_controller.projects.items.len);
        try std.testing.expect(std.mem.indexOf(u8, h.state.sidebarNotice(), "Could not create a Verde folder") != null);
    }

    // 6. "Not now": closes dialog without creating a folder, opening a workspace,
    //    or marking MCP answered.
    {
        var h: Harness = undefined;
        try h.init();
        defer h.deinit();

        h.state.dismissProviderOnboarding();
        try std.testing.expect(!h.state.settings_controller.provider_onboarding_visible);
        try std.testing.expectEqual(@as(usize, 0), h.state.project_controller.projects.items.len);
        try std.testing.expectError(error.FileNotFound, h.tmp_home.dir.access(io, "Verde", .{}));
        try std.testing.expect(!h.state.settings_controller.mcp_onboarding_visible);
        try std.testing.expect(!h.state.app_config.mcp_onboarding_completed);
    }

    // 7. OpenCode "Start free, no account": first chat and subsequent new chats
    //    start with the recorded safe model even when Big Pickle is first or the
    //    safe model is no longer listed; an explicit user choice of Big Pickle is kept.
    {
        const provider_recipes = @import("../app/provider_recipes.zig");
        var h: Harness = undefined;
        try h.init();
        defer h.deinit();

        try h.tmp_pref.dir.writeFile(io, .{
            .sub_path = "opencode-free-accepted",
            .data = provider_recipes.OPENCODE_FREE_MODEL ++ "\n",
        });
        var pref_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const pref_len = try h.tmp_pref.dir.realPath(io, &pref_buf);
        const marker_path = try std.fs.path.join(h.arena.allocator(), &.{ pref_buf[0..pref_len], "opencode-free-accepted" });
        h.state.provider_controller.opencode_free_marker_override = marker_path;

        provider_setup.startEngine(&h.state, .opencode);
        h.engine.snap = .{ .provider = .opencode, .phase = .ready };
        provider_setup.poll(&h.state, 100);

        try std.testing.expectEqual(@as(usize, 1), h.state.project_controller.projects.items.len);
        const project = &h.state.project_controller.projects.items[0];
        try std.testing.expectEqual(Provider.opencode, project.threads.items[0].provider);
        try std.testing.expectEqualStrings(provider_recipes.OPENCODE_FREE_MODEL, project.threads.items[0].model_ref.?);

        // Live catalog arrives with Big Pickle first; first chat and a newly created
        // second chat both stay on the recorded safe model.
        const big_pickle_first = [_]@import("headless").provider_types.ModelInfo{
            .{ .provider_id = "opencode", .provider_name = "OpenCode", .model_id = "big-pickle", .model_name = "Big Pickle" },
            .{ .provider_id = "opencode", .provider_name = "OpenCode", .model_id = "deepseek-v4.1-flash-free", .model_name = "DeepSeek V4.1 Flash Free" },
        };
        try h.state.populateOpencodeModelOptions(&big_pickle_first);
        h.state.normalizeCurrentOpencodeThreadModel();
        provider_controller.normalizeFirstChatModelFromLiveCatalog(&h.state, .opencode);
        try std.testing.expectEqualStrings(provider_recipes.OPENCODE_FREE_MODEL, project.threads.items[0].model_ref.?);

        const second_idx = try project.addThread(h.state.allocator);
        try h.state.applyNewChatDefaults(0, second_idx);
        try std.testing.expectEqual(Provider.opencode, project.threads.items[second_idx].provider);
        try std.testing.expectEqualStrings(provider_recipes.OPENCODE_FREE_MODEL, project.threads.items[second_idx].model_ref.?);

        // Safe model disappears (only Big Pickle left): Verde still never switches
        // to Big Pickle on its own.
        h.state.clearOpencodeModelOptions();
        const big_pickle_only = [_]@import("headless").provider_types.ModelInfo{
            .{ .provider_id = "opencode", .provider_name = "OpenCode", .model_id = "big-pickle", .model_name = "Big Pickle" },
        };
        try h.state.populateOpencodeModelOptions(&big_pickle_only);
        h.state.settings_controller.provider_setup.first_chat_pending_model_provider = .opencode;
        provider_controller.normalizeFirstChatModelFromLiveCatalog(&h.state, .opencode);
        try std.testing.expectEqualStrings(provider_recipes.OPENCODE_FREE_MODEL, project.threads.items[0].model_ref.?);

        // If the user explicitly chooses Big Pickle themselves, Verde preserves it.
        if (project.threads.items[0].model_ref) |old| h.state.allocator.free(old);
        project.threads.items[0].model_ref = try h.state.allocator.dupeSentinel(u8, "opencode/big-pickle", 0);
        h.state.normalizeCurrentOpencodeThreadModel();
        try std.testing.expectEqualStrings("opencode/big-pickle", project.threads.items[0].model_ref.?);
    }
}

test "pasted-code layout: hidden behind I have a code when browser returns, visible and focused when expected" {
    const storage_mod = @import("../state/storage.zig");
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPath(std.testing.io, &path_buf);
    var storage = try storage_mod.Storage.initWithPrefPath(allocator, path_buf[0..path_len]);
    defer storage.deinit();
    var state = try runtime.AppState.init(allocator, &storage, @import("../app/config.zig").AppConfig{}, .{ .gl_texture_uploads_enabled = false, .browser_textures_enabled = false });
    defer {
        wipeCodeField(allocator);
        resetInput();
        focus_stop_count = 0;
        text_line_count = 0;
        state.lifecycle.clearDirty();
        state.deinit();
    }

    const Fake = struct {
        const Self = @This();
        snap: provider_setup.EngineSnapshot = .{
            .provider = .claude,
            .phase = .waiting_for_sign_in,
            .can_reopen_page = true,
            .code_prompt = .sometimes,
            .expects_pasted_code = false,
        },
        fn handle(self: *Self) provider_setup.EngineHandle {
            return .{
                .ctx = self,
                .vtable = &.{
                    .start = struct {
                        fn run(c: *anyopaque, provider: Provider) void {
                            const s: *Self = @ptrCast(@alignCast(c));
                            s.snap.provider = provider;
                        }
                    }.run,
                    .snapshot = struct {
                        fn run(c: *anyopaque, _: std.mem.Allocator) anyerror!provider_setup.EngineSnapshot {
                            return @as(*Self, @ptrCast(@alignCast(c))).snap;
                        }
                    }.run,
                    .details = struct {
                        fn run(_: *anyopaque, _: std.mem.Allocator) anyerror![]const u8 {
                            return "";
                        }
                    }.run,
                    .choose = struct {
                        fn run(_: *anyopaque, _: []const u8) void {}
                    }.run,
                    .submit_code = struct {
                        fn run(_: *anyopaque, _: []const u8) void {}
                    }.run,
                    .reopen_page = struct {
                        fn run(_: *anyopaque) void {}
                    }.run,
                    .cancel = struct {
                        fn run(_: *anyopaque) void {}
                    }.run,
                },
            };
        }
    };
    const hasStatusText = struct {
        fn check(needle: []const u8) bool {
            for (text_lines[0..text_line_count]) |*line| {
                if (std.mem.indexOf(u8, line.text(), needle) != null) return true;
            }
            return false;
        }
    }.check;

    theme.applyTheme(1.0);
    resetInput();
    var fake: Fake = .{};
    state.settings_controller.provider_setup.setEngineForTesting(allocator, fake.handle());
    state.settings_controller.provider_onboarding_visible = true;
    provider_setup.startEngine(&state, .claude);

    // Case 1: browser normally returns on its own -> "I have a code" button, field hidden & unfocused.
    provider_setup.poll(&state, 100);
    const layout_browser = engineSetupLayout(&state, 1280.0, 900.0);
    try std.testing.expect(layout_browser.have_code_btn != null);
    try std.testing.expect(layout_browser.code_field == null);
    try std.testing.expect(layout_browser.code_submit == null);
    try std.testing.expect(layout_browser.reopen_btn != null);
    render(&state, 1280.0, 900.0);
    try std.testing.expect(hasStatusText("Sign in on the page we just opened."));
    try std.testing.expect(!hasStatusText(PASTE_CODE_HINT));
    try std.testing.expect(!code_field_focused);
    try std.testing.expect(!wantsTextInput(&state));

    // Case 2: fallback link expects a pasted code -> field visible & focused at once,
    // no "I have a code" button, plain hint shown, and typing works without clicking first.
    fake.snap.expects_pasted_code = true;
    provider_setup.poll(&state, 200);
    const layout_paste = engineSetupLayout(&state, 1280.0, 900.0);
    try std.testing.expect(layout_paste.code_field != null);
    try std.testing.expect(layout_paste.code_submit != null);
    try std.testing.expect(layout_paste.have_code_btn == null);
    try std.testing.expect(layout_paste.reopen_btn != null);
    render(&state, 1280.0, 900.0);
    try std.testing.expect(hasStatusText(PASTE_CODE_HINT));
    try std.testing.expect(code_field_focused);
    try std.testing.expect(wantsTextInput(&state));
    try std.testing.expect(handleTextInput(&state, "abc123"));
    try std.testing.expectEqualStrings("abc123", code_field.value());

    // Keyboard navigation can still move focus off the field without render stealing it back.
    const tab: palette.event.KeyEvent = .{ .key = .tab };
    try std.testing.expect(handleKeyDown(&state, &tab));
    try std.testing.expect(!code_field_focused);
    render(&state, 1280.0, 900.0);
    try std.testing.expect(!code_field_focused);
}
