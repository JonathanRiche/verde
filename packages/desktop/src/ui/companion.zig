//! Machine-wide Companion overlay: a character dock that summarizes what is
//! running and what needs the user, and an orchestration panel with the
//! needs-you inbox, the companion's crew of delegated chats, the conversation
//! or the scheduled-tasks view, and the shared composer. Characters are vector
//! art drawn from the theme.

const std = @import("std");
const palette = @import("palette");
const app_config = @import("../app/config.zig");
const controller = @import("../state/companion_controller.zig");
const live_voice = @import("../state/live_voice_controller.zig");
const companion_roster = @import("../state/companion_roster.zig");
const provider_models = @import("../state/provider_models.zig");
const runtime = @import("runtime.zig");
const needs_view = @import("needs_you_view.zig");
const daemon_features = @import("../daemon/features.zig");
const theme = @import("theme.zig");
const text_measure = @import("text_measure.zig");
const wrapped_lines = @import("wrapped_lines.zig");
const tooltip = @import("tooltip.zig");
const context_menu = @import("context_menu.zig");
const text_edit = @import("text_edit.zig");
const companion_art = @import("companion_art.zig");
const companion_art_data = @import("companion_art_data.zig");
const rules_panel = @import("companion_rules_panel.zig");
const delegations_panel = @import("companion_delegations_panel.zig");
const memory_panel = @import("companion_memory_panel.zig");
const skills_panel = @import("companion_skills_panel.zig");
const files_panel = @import("companion_files_panel.zig");
const crew_exchange = @import("crew_exchange.zig");
const companion_chat_bits = @import("companion_chat_bits.zig");
const skill_use_chips = @import("skill_use_chips.zig");
const skill_uses = @import("../state/skill_uses.zig");
const chat_types = @import("../state/chat_types.zig");
const quiet_markers = @import("../chat/quiet_markers.zig");
const chat_find = @import("chat_find.zig");
const file_icons = @import("file_icons.zig");
const mentions = @import("verde_remote").mentions;
const builtin = @import("builtin");
const profiler = @import("../runtime/profiler.zig");
const platform_runtime = @import("platform_runtime");

// Keep settings_modal tests on the registered root suite without editing main.zig.
test {
    _ = @import("settings_modal.zig");
}

const log = std.log.scoped(.companion_ui);

// Logical-unit geometry tokens (multiplied by the display scale).
/// Collapsed bubble diameter; the pill that carries a notification is as tall.
const DOCK_BUBBLE: f32 = 44.0;
/// Inset of the character inside the bubble so it sits inside the ring.
const DOCK_AVATAR_INSET: f32 = 6.0;
/// Notification text in the pill, beside the bubble.
const DOCK_TEXT_FONT: f32 = 11.5;
const DOCK_TEXT_PAD: f32 = 14.0;
const DOCK_TEXT_MAX: f32 = 220.0;
/// Room kept between the bubble and the window edge for its badge and shadow.
const DOCK_EDGE_MARGIN: f32 = 6.0;
/// Open/close transition: the panel slides this far in from the right while
/// it fades; the dock crossfades the other way.
const PANEL_SLIDE: f32 = 28.0;
const OPEN_MS: i64 = 220;
const CLOSE_MS: i64 = 160;
const PANEL_WIDTH: f32 = 420.0;
const PANEL_INSET: f32 = 10.0;
const HEADER_HEIGHT: f32 = 64.0;
/// Gap between the floating panel's bottom and the chat composer below it.
const COMPOSER_GUTTER: f32 = 10.0;
/// Gap between the pane header row and the floating panel's top edge.
const PANEL_HEADER_GAP: f32 = 8.0;
/// The floating panel only stops above the chat composer while it keeps at
/// least this height; shorter windows keep the full-height panel.
const PANEL_MIN_ABOVE_COMPOSER: f32 = 380.0;
const FOOTER_HEIGHT: f32 = 132.0;
const CONTENT_INSET: f32 = 14.0;
const SECTION_TITLE_HEIGHT: f32 = 24.0;
const INBOX_ROW_HEIGHT: f32 = 46.0;
const ROW_GAP: f32 = 6.0;
/// Space between the header (or inbox/crew) and the conversation clip.
const BODY_TOP_GAP: f32 = 12.0;
const MAX_INBOX_ROWS_SHOWN: usize = 3;
/// Crew: a one-line summary header, then one-line rows when open.
const CREW_HEADER_HEIGHT: f32 = 26.0;
const CREW_LINE_HEIGHT: f32 = 30.0;
const CREW_LINE_GAP: f32 = 4.0;
/// Expanded panel: the crew moves into a right-hand column this wide, like a
/// chat's linked-chats drawer, when the conversation keeps at least
/// CREW_COLUMN_MIN_CONTENT beside it.
const CREW_COLUMN_WIDTH: f32 = 300.0;
const CREW_COLUMN_MIN_CONTENT: f32 = 460.0;
const CREW_COLUMN_PAD: f32 = 12.0;
/// In the side panel the open crew takes at most this share of the body.
const CREW_STACK_MAX_SHARE: f32 = 0.5;
/// Preview tooltips on crew rows are capped to this width.
const CREW_TOOLTIP_MAX: f32 = 360.0;
/// Lines of the request on the approval card.
const APPROVAL_LINES: usize = 4;
const APPROVAL_HEIGHT: f32 = 104.0 + 16.0 * @as(f32, APPROVAL_LINES - 1);
const ERROR_STRIP_HEIGHT: f32 = 30.0;
const RECAP_HEIGHT: f32 = 42.0;
/// Live voice strip: status row plus up to two caption lines.
/// Live voice call pill (floating over the conversation) and its parts.
const LIVE_PILL_H: f32 = 52.0;
const LIVE_PILL_BUTTON: f32 = 38.0;
const LIVE_PILL_METER_W: f32 = 112.0;
const LIVE_PILL_ERROR_W: f32 = 240.0;
const LIVE_CAPTION_FONT: f32 = 11.5;
/// "<speaker> · voice" label above saved Live voice lines (mobile style).
const VOICE_LABEL_H: f32 = 16.0;
const VOICE_LABEL_FONT: f32 = 10.5;
const HEADER_BUTTON: f32 = 28.0;
const MENU_ROW_HEIGHT: f32 = 40.0;
const MENU_ACTION_HEIGHT: f32 = 34.0;
const BRAIN_ROW_HEIGHT: f32 = 30.0;
const SUGGESTION_HEIGHT: f32 = 36.0;
/// Empty-conversation suggestion rows: list-row height and spacing.
const EMPTY_ROW_HEIGHT: f32 = 38.0;
const EMPTY_ROW_GAP: f32 = 2.0;
const EMPTY_ROW_FONT: f32 = 13.5;
/// Left and right inner padding of a suggestion row (label / chevron).
const EMPTY_ROW_PAD: f32 = 14.0;
/// Empty-state tagline and pitch: the app's 13px secondary tier.
const EMPTY_META_FONT: f32 = 13.0;
/// Conversation text uses the chat transcript's face, size and leading
/// (chat_panel TRANSCRIPT_MARKDOWN_FONT_SIZE / markdownOptions), so a
/// companion reply reads like any other chat.
const TRANSCRIPT_FONT_CSS: f32 = 18.0;
const TRANSCRIPT_LINE_HEIGHT_FACTOR: f32 = 1.43;
/// Tool traces and system notes: one readable line under the reply text
/// (they were 10.5–11px and read as noise).
const TRACE_FONT: f32 = 12.0;
/// Header meta (brain line), tooltips, row details and footer labels.
const META_FONT: f32 = 12.0;
const NOTE_FONT: f32 = 12.5;
const TRACE_LINE_HEIGHT: f32 = 18.0;
const TRACE_ROW_HEIGHT: f32 = 26.0;
/// R8 compact live status row pinned at the bottom of the conversation.
const LIVE_STATUS_H: f32 = 34.0;
/// Pending (in-flight) frame rows start at this sequence (`projectCompanionPending`).
const PENDING_SEQUENCE: i64 = 1_000_000;
const NOTE_ROW_HEIGHT: f32 = 24.0;
/// A "🧩 Using skill" chip under the tool row that opened it.
const SKILL_ROW_HEIGHT: f32 = 30.0;
const SKILL_FONT: f32 = 12.5;
/// Smaller UI text (schedule details) keeps the compact panel leading.
const LINE_HEIGHT_FACTOR: f32 = 1.45;
/// Reading column cap, matching chat_panel CHAT_CONTENT_MAX_WIDTH; matters
/// once the panel is expanded to the workspace width.
const READING_MAX_CSS: f32 = 900.0;
const MAX_WRAP_LINES: usize = 64;
const USER_MAX_LINES: usize = 10;
const ASSISTANT_MAX_LINES: usize = 64;
/// Scheduled-tasks view: a summary row per schedule, controls on its right.
const SCHEDULE_ROW_HEIGHT: f32 = 62.0;
const SCHEDULE_ROW_GAP: f32 = 8.0;
const SCHEDULE_CONTROL_H: f32 = 24.0;
const SCHEDULE_TOGGLE_W: f32 = 30.0;
const SCHEDULE_TOGGLE_H: f32 = 16.0;
const SCHEDULE_RUN_W: f32 = 46.0;
const SCHEDULE_YES_W: f32 = 44.0;
const SCHEDULE_NO_W: f32 = 40.0;
const SCHEDULE_DETAIL_FONT: f32 = 12.0;
const SCHEDULE_NAME_MAX_LINES: usize = 3;
const SCHEDULE_PROMPT_MAX_LINES: usize = 14;
const SCHEDULE_ERROR_MAX_LINES: usize = 4;
/// Name, prompt, and last error of the expanded row.
const MAX_SCHEDULE_BLOCKS: usize = 3;
/// Example the empty state puts in the composer (not sent).
pub const SCHEDULE_SUGGESTION = "Every weekday at 9:00, check CI for every workspace and tell me what failed.";
/// Codicon "watch" (a clock face) for the header's scheduled-tasks button.
const NF_COD_WATCH = "\u{EB7B}";
const NF_COD_CLOSE = "\u{EA76}";
const NF_COD_COMMENT = "\u{EA6B}";
const NF_COD_SPARKLE = "\u{EC10}";

const MAX_COMPANION_MENTION_ROWS: usize = 6;
const MAX_CONVERSATION_MENTION_HITS: usize = 64;
const MAX_ITEM_MENTIONS: usize = 16;

const CompanionMentionPopupHits = struct {
    panel_rect: palette.Rect = .{},
    row_count: usize = 0,
    row_rects: [MAX_COMPANION_MENTION_ROWS]palette.Rect = @as([MAX_COMPANION_MENTION_ROWS]palette.Rect, @splat(.{})),
    row_indices: [MAX_COMPANION_MENTION_ROWS]usize = @as([MAX_COMPANION_MENTION_ROWS]usize, @splat(0)),
};

var companion_mention_hits: CompanionMentionPopupHits = .{};

const ConversationMentionHit = struct {
    rect: palette.Rect = .{},
    href_buf: [256]u8 = undefined,
    href_len: usize = 0,

    fn href(self: *const ConversationMentionHit) []const u8 {
        return self.href_buf[0..self.href_len];
    }
};

var conversation_mention_hits: [MAX_CONVERSATION_MENTION_HITS]ConversationMentionHit = @as([MAX_CONVERSATION_MENTION_HITS]ConversationMentionHit, @splat(.{}));
var conversation_mention_hit_count: usize = 0;

fn recordConversationMentionHit(rect: palette.Rect, href_slice: []const u8) void {
    if (conversation_mention_hit_count >= MAX_CONVERSATION_MENTION_HITS) return;
    if (href_slice.len == 0 or href_slice.len > 256) return;
    var hit: ConversationMentionHit = .{ .rect = rect, .href_len = href_slice.len };
    @memcpy(hit.href_buf[0..href_slice.len], href_slice);
    conversation_mention_hits[conversation_mention_hit_count] = hit;
    conversation_mention_hit_count += 1;
}

fn conversationMentionHitAt(x: f32, y: f32) ?*const ConversationMentionHit {
    var i = conversation_mention_hit_count;
    while (i > 0) {
        i -= 1;
        const hit = &conversation_mention_hits[i];
        if (pointInRect(hit.rect, x, y)) return hit;
    }
    return null;
}

fn companionMentionPopupWantsPointerAt(state: *const runtime.AppState, x: f32, y: f32) bool {
    if (!state.hasActiveCompanionMentionSearch() or !state.companion_composer.focused) return false;
    if (companion_mention_hits.row_count == 0) return false;
    if (!pointInRect(companion_mention_hits.panel_rect, x, y)) return false;
    for (companion_mention_hits.row_rects[0..companion_mention_hits.row_count]) |row| {
        if (pointInRect(row, x, y)) return true;
    }
    return false;
}

fn handleCompanionMentionPopupClick(state: *runtime.AppState, x: f32, y: f32, down: bool) bool {
    if (!state.hasActiveCompanionMentionSearch() or !state.companion_composer.focused) return false;
    if (companion_mention_hits.row_count == 0) return false;
    if (!pointInRect(companion_mention_hits.panel_rect, x, y)) return false;
    if (!down) return true;
    for (companion_mention_hits.row_rects[0..companion_mention_hits.row_count], 0..) |row, i| {
        if (pointInRect(row, x, y)) {
            _ = state.selectFileSearchResult(companion_mention_hits.row_indices[i]);
            refreshAfterAction(state);
            return true;
        }
    }
    return true;
}

pub const Geometry = struct {
    window: palette.Rect,
    /// Bubble alone, or the pill (bubble + notification text) when one shows.
    dock: palette.Rect,
    /// The round bubble that holds the character.
    dock_bubble: palette.Rect,
    dock_avatar: palette.Rect,
    /// Notification text area; zero-sized when the bubble shows no text.
    dock_text: palette.Rect,
    panel: palette.Rect,
    /// The open panel is a flush column at the right of the pane area that
    /// the panes reflow around (`paneReserve`), not a floating card.
    docked: bool = false,
    header: palette.Rect,
    avatar: palette.Rect,
    name_button: palette.Rect,
    prev_button: palette.Rect,
    next_button: palette.Rect,
    new_button: palette.Rect,
    /// Clock: toggles the scheduled-tasks view.
    schedules_button: palette.Rect,
    /// Expands the panel over the workspace (full chat size) and back.
    expand_button: palette.Rect,
    /// Header mic: starts and ends Live voice.
    live_button: palette.Rect,
    search_button: palette.Rect = .{},
    close_button: palette.Rect,
    inbox: palette.Rect,
    /// Crew section: summary header plus the open list; zero-sized when the
    /// companion has no crew or the schedules view is shown.
    crew: palette.Rect,
    /// Slim crew strip right above the sidecar composer; zero-sized when idle.
    crew_strip: palette.Rect = .{},
    /// Right-hand crew column of the expanded panel; zero-sized when the crew
    /// stacks above the conversation instead.
    crew_column: palette.Rect,
    /// Zero-sized while the schedules view replaces it.
    conversation: palette.Rect,
    /// Scheduled-tasks view body; zero-sized in the conversation view.
    schedules: palette.Rect,
    approval: palette.Rect,
    error_strip: palette.Rect,
    recap: palette.Rect,
    footer: palette.Rect,
    /// Main view (R2.2): the expanded panel with the full header.
    full: bool = false,
    /// Full header controls: scope pill, brain, budget meter, "⋯".
    scope_button: palette.Rect = .{},
    brain_button: palette.Rect = .{},
    budget_meter: palette.Rect = .{},
    more_button: palette.Rect = .{},
    /// Right panel (Needs you · Activity · Crew · Routines · Memory · ⚙︎);
    /// zero-sized when the full view is too narrow for it.
    right_panel: palette.Rect = .{},
    tabs: [FULL_TAB_COUNT]palette.Rect = @as([FULL_TAB_COUNT]palette.Rect, @splat(.{})),
    tab_body: palette.Rect = .{},
};

const FULL_TAB_COUNT = std.enums.values(controller.FullTab).len;
const FULL_HEADER_HEIGHT: f32 = 84.0;
const RIGHT_PANEL_WIDTH: f32 = 360.0;
/// Underlined tab strip (mockup §4): 13px labels, 36px tall rows.
const FULL_TAB_H: f32 = 36.0;
const FULL_TAB_FONT: f32 = 13.0;
/// Inner padding of the right panel's body and tab strip.
const RAIL_PAD: f32 = 16.0;

/// Rebuilds Companion-only hits before events are routed.
pub fn refreshHits(state: *runtime.AppState, width: f32, height: f32) void {
    if (!state.isCompanionEnabled()) {
        if (state.live_voice.engine != null) state.live_voice.stop(state);
        state.reconcileCompanionAvailability();
        // Approvals in ordinary chats still belong in the always-visible
        // Needs-you count and inbox when companions are turned off.
        state.syncCompanionInbox();
        // Still collects answers: a paired host's one request slot stays
        // taken until they are.
        skills_panel.tick(state, false);
        files_panel.tick(state, false);
        delegations_panel.tick(state, false);
        return;
    }
    state.syncCompanionProjection();
    reconcileSheets(state);
    state.live_voice.tick(state);
    const companion = &state.companion_controller;
    const schedules = state.companion_schedules.tick(companion, state.storage.pref_path, companion.visibility == .sidecar_open, platform_runtime.unixTimestampMs());
    if (schedules.ran) state.setSidebarNotice("Scheduled task started.");
    if (schedules.changed) state.markDirty();
    rules_panel.tick(state);
    skills_panel.tick(state, inspectorTabShown(state, .skills));
    files_panel.tick(state, inspectorTabShown(state, .files));
    delegations_panel.tick(state, inspectorTabShown(state, .decisions));
    companion.frame_width = width;
    companion.frame_height = height;
    const geometry = computeGeometry(state, width, height);
    if (companion.visibility == .sidecar_open) state.syncCompanionComposer(composerRect(geometry.footer));
    registerHits(state, geometry);
}

fn refreshAfterAction(state: *runtime.AppState) void {
    refreshHits(state, state.companion_controller.frame_width, state.companion_controller.frame_height);
    state.markDirty();
}

/// Routes pointer buttons only when the visible Companion surface is hit.
pub fn handleMouseButton(state: *runtime.AppState, x: f32, y: f32, button: u8, down: bool, clicks: u8) bool {
    if (!state.isCompanionEnabled()) return false;
    if (needs_view.tabActive() and state.companion_controller.menu == .none and needs_view.handleMouseButton(state, x, y, button, down, clicks)) return true;
    if (state.companion_controller.visibility == .sidecar_open and state.companion_controller.menu == .none and button == 1) {
        if (handleCompanionMentionPopupClick(state, x, y, down)) return true;
        if (state.handleMentionChipMouseButton(.companion, x, y, down)) return true;
    }
    if (inspectorTabShown(state, .memory) and memory_panel.handleMenuPointer(state, inspectorTabBody(state), x, y, button, down)) return true;
    if (inspectorTabShown(state, .skills) and skills_panel.handleMenuPointer(state, inspectorTabBody(state), x, y, button, down)) return true;
    const result = state.companion_controller.handlePointerButton(x, y, button, down);
    if (button == 1 and !down) {
        if (state.companion_controller.endDockPress()) |was_click| {
            if (was_click) state.openCompanion();
            refreshAfterAction(state);
            return true;
        }
    }
    const companion = &state.companion_controller;
    if (button == 1 and !down and name_dragging) {
        name_dragging = false;
        return true;
    }
    if (button == 1 and !down and memory_panel.endDrag()) return true;
    if (button == 1 and !down and skills_panel.endDrag()) return true;
    if (button == 1 and !down and (rules_panel.endFieldDrag() or delegations_panel.endFieldDrag())) return true;
    // Any other click takes the keyboard from the text (Save leaves it there).
    if (down and result.action != .memory_text and result.action != .memory_save) memory_panel.blur();
    if (down and result.action != .skill_text and result.action != .skill_control) skills_panel.blur();
    if (down and button == 3 and companion.menu == .none and companion.hitAt(x, y) == .memory_text) {
        memory_panel.openMenu(state, x, y);
        return true;
    }
    if (down and button == 3 and companion.menu == .none and companion.hitAt(x, y) == .skill_text) {
        skills_panel.openMenu(state, x, y);
        return true;
    }
    if (down and !result.consumed) rules_panel.blurField();
    if (down and result.action != .decision_field) delegations_panel.blurField();
    if (button == 1 and !down and companion.text_dragging) {
        companion.endTextDrag();
        state.markDirty();
        return true;
    }
    if (down and !result.consumed) {
        companion.conversation_focused = false;
        // A click elsewhere hands the keyboard back from the main view.
        companion.main_focus = null;
        companion.main_focus_visible = false;
    }
    if (down and result.action != null and result.action.? == .menu_dismiss) {
        // Outside a popover: close it and let the click through.
        companion.closeMenu();
        // Hits only: the click goes on to the app this same event.
        refreshSheetHits(state);
        return false;
    }
    if (down and !result.consumed and companion.menu.isSheet() and companion.sheet.focus != null) {
        // A click elsewhere in the app takes the keyboard back from the sheet.
        companion.sheet.focus = null;
        companion.sheet.focus_visible = false;
        name_dragging = false;
        state.markDirty();
    }
    if (down and button == 1 and companion.crew_strip_open) {
        if (!result.consumed or (result.action != null and result.action.? != .crew_strip_toggle and result.action.? != .crew_open)) {
            companion.crew_strip_open = false;
            state.markDirty();
        }
    }
    if (!result.consumed) return false;
    if (down and button == 1) companion.dismissScheduleConfirmUnless(result.action, result.index);
    if (down and button == 1) {
        companion.main_focus_visible = false;
        if (result.action) |action| {
            const grouped = action == .full_tab or action == .shared_file_filter;
            companion.main_focus = for (companion.main_stops[0..companion.main_stop_count]) |stop| {
                if (stop.action == action and (grouped or stop.index == result.index)) break stop;
            } else null;
        }
    }
    if (down and companion.visibility == .sidecar_open and companion.menu == .none and
        handleConversationPress(state, x, y, button, clicks, result.action)) return true;
    if (result.action) |action| {
        switch (action) {
            // A bubble press opens on release, unless it turns into a drag.
            .open => if (down) state.companion_controller.beginDockPress(x, y),
            .collapse => state.closeCompanion(),
            .approve => if (drawn_approval.cut)
                openFullView(state, state.companion_roster.active_index, null)
            else
                answerApproval(state, .approve),
            .deny => answerApproval(state, .deny),
            .switch_prev => state.cycleCompanion(false),
            .switch_next => state.cycleCompanion(true),
            .companion_menu => state.companion_controller.openMenu(.companions),
            .full_scope => {
                state.prepareCompanionScopeMenu();
                state.companion_controller.openMenu(.scope);
            },
            .full_more => state.companion_controller.openMenu(.more),
            .full_tab => if (result.index < FULL_TAB_COUNT) {
                state.companion_controller.full_tab = @fromBackingInt(@intCast(result.index));
                state.requestCompanionReads();
            },
            .card_action => handleCardAction(state, result.index / 4, @intCast(result.index % 4)),
            .memory_file, .memory_text, .memory_save => if (down and button == 1) {
                memory_panel.press(state, inspectorTabBody(state), action, result.index, x, y, clicks);
            },
            .skill_row, .skill_control, .skill_text => if (down and button == 1) {
                skills_panel.press(state, inspectorTabBody(state), action, result.index, x, y, clicks);
            },
            .shared_file_row, .shared_file_filter, .shared_file_retry => if (down and button == 1) files_panel.activate(state, action, result.index),
            .rule_control, .rule_field, .rule_scope, .rule_pick => if (down and button == 1) {
                const main = mainViewGeometry(state) orelse computeGeometry(state, companion.frame_width, companion.frame_height);
                rules_panel.press(state, main.tab_body, action, result.index, x, y, clicks);
            },
            .decision_control, .decision_field => if (down and button == 1) delegations_panel.press(state, inspectorTabBody(state), action, result.index, x, clicks),
            .budget_step => state.stepActiveCompanionBudget(result.index == 1),
            .routines_freely => state.toggleActiveCompanionRoutinesFreely(),
            .next_stop => if (state.companion_controller.handleScheduleAction(.schedule_toggle, result.index)) |intent| {
                _ = state.companion_schedules.submit(intent);
            },
            .next_redirect => {
                // Show that routine opened in the Routines tab.
                state.companion_controller.full_tab = .routines;
                if (state.companion_controller.handleScheduleAction(.schedule_expand, result.index)) |intent| _ = state.companion_schedules.submit(intent);
            },
            .brain_menu => state.companion_controller.openMenu(.brain),
            .menu_dismiss => state.companion_controller.closeMenu(),
            .menu_select_companion, .menu_new_companion, .menu_new_conversation, .menu_edit, .menu_rename, .menu_orders, .menu_remove, .menu_lead => {
                // A click moves menu focus there without showing the ring.
                state.companion_controller.sheet.focus_visible = false;
                runMenuAction(state, action, result.index);
            },
            .recap => state.sendCompanionRecap(),
            .sheet_backdrop, .sheet_body, .sheet_home, .sheet_name_field, .sheet_name_suggest, .sheet_tab, .sheet_look, .sheet_shape, .sheet_color, .sheet_color_reset, .sheet_scope, .sheet_scope_workspace, .sheet_brain, .sheet_model, .sheet_catalog_retry, .sheet_effort, .sheet_speed, .sheet_autonomy, .sheet_cancel, .sheet_submit => {
                if (down and button == 1) handleSheetPress(state, x, action, result.index, clicks);
            },
            .brain_provider => state.selectCompanionBrainProvider(result.index),
            .brain_model => state.setCompanionBrain(result.index),
            .brain_reasoning => state.setCompanionReasoning(result.index),
            .brain_speed => state.setCompanionFast(result.index == 1),
            .skill_use => if (down and button == 1) openSkillItem(state, result.index),
            .exchange => if (down and button == 1) toggleExchangeItem(state, result.index),
            .live_status => state.companion_controller.live_details_open = !state.companion_controller.live_details_open,
            .text_copy => {
                copyConversationSelection(state);
                state.companion_controller.closeMenu();
            },
            .text_select_all => {
                selectAllConversation(state, computeGeometry(state, state.companion_controller.frame_width, state.companion_controller.frame_height).conversation);
                state.companion_controller.closeMenu();
            },
            .crew_open => {
                // Opened from the list: auto-tidy drops it once it is done.
                state.companion_controller.crew_strip_open = false;
                state.companion_controller.noteCrewOpened(result.index);
                state.openCompanionChatRow(false, result.index);
            },
            .crew_toggle => state.companion_controller.toggleCrewList(),
            .crew_strip_toggle => state.companion_controller.crew_strip_open = !state.companion_controller.crew_strip_open,
            .crew_done_toggle => state.companion_controller.toggleCrewDone(),
            .crew_show_all => state.companion_controller.toggleCrewShowAll(),
            .crew_clear_done => state.clearCompanionCrewDone(),
            .inbox_open => state.openCompanionChatRow(true, result.index),
            .suggestion => state.sendCompanionSuggestion(result.index),
            .toggle_expand => state.companion_controller.expanded = !state.companion_controller.expanded,
            .schedules_view => {
                state.companion_controller.toggleSchedulesView();
                state.companion_schedules.requestRefresh();
            },
            .schedule_toggle, .schedule_run, .schedule_delete, .schedule_delete_confirm, .schedule_delete_cancel, .schedule_expand => {
                if (state.companion_controller.handleScheduleAction(action, result.index)) |intent| {
                    if (!state.companion_schedules.submit(intent)) {
                        state.companion_controller.schedule_pending.clear();
                        state.companion_controller.setSchedulesError("Too many schedule changes at once. Try again in a moment.");
                        state.companion_schedules.requestRefresh();
                    }
                }
            },
            .schedule_suggestion => state.prefillCompanionComposer(SCHEDULE_SUGGESTION),
            .live_toggle => state.toggleLiveVoice(),
            .search_toggle => {
                if (state.companionMainViewActive()) {
                    const pane_id = state.focusedWorkspaceChatPaneId();
                    if (chat_find.isOpenForChatPane(pane_id, state.currentProject().id, state.currentThread().local_thread_id)) {
                        chat_find.close(state, true);
                    } else {
                        chat_find.openForChatPane(state, pane_id, null);
                    }
                } else if (chat_find.isOpenForCompanionSidecar()) {
                    chat_find.close(state, true);
                } else {
                    chat_find.openForCompanionSidecar(state, null);
                }
            },
            .live_mute => state.toggleLiveVoiceMute(),
            .live_end => if (state.live_voice.engine != null) state.live_voice.stop(state) else state.live_voice.dismissError(),
            .live_interrupt => state.live_voice.interrupt(),
            .live_settings => if (state.companion_controller.menu == .live_settings) state.companion_controller.closeMenu() else {
                state.companion_controller.openMenu(.live_settings);
                state.live_voice.openSettings(state);
            },
            .live_captions => state.companion_controller.live_captions_shown = !state.companion_controller.live_captions_shown,
            .live_provider => state.live_voice.chooseProvider(state, result.index),
            .live_voice => state.live_voice.chooseVoice(state, result.index),
            .live_pill => {},
            .panel, .body => {},
        }
        if (action != .panel and action != .body and action != .live_pill) refreshAfterAction(state);
    }
    if (button == 1 and state.companion_controller.visibility == .sidecar_open and
        (result.action == null or result.action.? == .panel))
    {
        _ = state.routeCompanionComposerMouseButton(x, y, down, clicks);
    }
    return true;
}

/// Starts a selection (click/drag, double-click word, triple-click message)
/// or opens the Copy / Select all menu on right-click in the conversation or
/// an expanded schedule's detail.
fn handleConversationPress(state: *runtime.AppState, x: f32, y: f32, button: u8, clicks: u8, action: ?controller.HitAction) bool {
    const companion = &state.companion_controller;
    const geometry = computeGeometry(state, companion.frame_width, companion.frame_height);
    const on_text = pointInRect(textArea(state, geometry), x, y) and (action == null or action.? == .body);
    if (!on_text) {
        // Clicking elsewhere in the panel (the composer, blank chrome) drops it.
        if (button == 1 and action != null and action.? == .panel) {
            companion.clearTextSelection();
            companion.conversation_focused = false;
        }
        return false;
    }
    const point = textPointAt(state, geometry, x, y) orelse return false;
    switch (button) {
        1 => {
            if (clicks <= 1 and companion.view == .conversation) {
                if (conversationMentionHitAt(x, y)) |mention_hit| {
                    var href_copy: [256]u8 = undefined;
                    const len = mention_hit.href_len;
                    @memcpy(href_copy[0..len], mention_hit.href_buf[0..len]);
                    companion.clearTextSelection();
                    _ = state.openMentionLink(href_copy[0..len]);
                    return true;
                }
            }
            if (clicks >= 3) {
                selectItemAt(state, geometry.conversation, point.item);
            } else if (clicks == 2) {
                selectWordAt(state, geometry.conversation, point);
            } else {
                companion.beginTextSelection(point);
            }
            state.blurCompanionComposer();
        },
        3 => {
            companion.conversation_focused = true;
            companion.openTextMenu(x, y);
        },
        else => return false,
    }
    refreshAfterAction(state);
    return true;
}

/// Ctrl/Cmd+C copies the conversation selection; Ctrl/Cmd+A selects the
/// whole conversation after a click in it. The composer keeps its own.
pub fn handleTextShortcut(state: *runtime.AppState, event: *const palette.event.KeyEvent, primary: bool) bool {
    if (!state.isCompanionEnabled()) return false;
    if (!event.down or event.repeat or !primary or event.mod.shift or event.mod.alt) return false;
    const companion = &state.companion_controller;
    if (companion.visibility != .sidecar_open or state.companion_composer.focused) return false;
    switch (event.key) {
        .c => {
            if (companion.textRange() == null) return false;
            copyConversationSelection(state);
            return true;
        },
        .a => {
            if (!companion.conversation_focused) return false;
            selectAllConversation(state, computeGeometry(state, companion.frame_width, companion.frame_height).conversation);
            state.markDirty();
            return true;
        },
        else => return false,
    }
}

/// Prevents underlying hover routing only inside the dock or panel.
pub fn handleMouseMotion(state: *runtime.AppState, x: f32, y: f32, dragging: bool) bool {
    if (!state.isCompanionEnabled()) return false;
    const companion = &state.companion_controller;
    if (needs_view.tabActive() and companion.menu == .none and needs_view.handleMouseMotion(state, x, y, dragging)) return true;
    if (name_dragging) {
        name_field.moveTo(nameOffsetAt(x), true);
        state.markDirty();
        return true;
    }
    if (inspectorTabShown(state, .memory) and memory_panel.dragTo(state, inspectorTabBody(state), x, y)) return true;
    if (inspectorTabShown(state, .skills) and skills_panel.dragTo(state, inspectorTabBody(state), x, y)) return true;
    {
        const main = mainViewGeometry(state) orelse computeGeometry(state, companion.frame_width, companion.frame_height);
        if (rules_panel.dragField(state, main.tab_body, x, y) or delegations_panel.dragField(state, main.tab_body, x)) return true;
    }
    if (companion.menu.isSheet() or companion.menu == .companions) {
        // Repaint hover only when the control under the pointer changes.
        const hover = companion.hitEntryAt(x, y);
        if (!std.meta.eql(hover, sheet_hover)) {
            sheet_hover = hover;
            state.markDirty();
        }
        if (companion.menu.isSheet()) return hover != null;
    }
    if (companion.text_dragging) {
        const geometry = computeGeometry(state, companion.frame_width, companion.frame_height);
        const schedules = companion.view == .schedules;
        const area = if (schedules) schedulesLayout(state, geometry).list else geometry.conversation;
        // Dragging past the top or bottom edge scrolls the text along.
        const step: f32 = if (y < area.y) -@min(area.y - y, companionScaled(24.0)) else if (y > area.y + area.h) @min(y - area.y - area.h, companionScaled(24.0)) else 0.0;
        if (step != 0.0) {
            if (schedules) companion.scrollSchedules(step) else companion.scrollConversation(step);
        }
        if (textPointAt(state, geometry, x, y)) |point| companion.extendTextSelection(point);
        state.markDirty();
        return true;
    }
    if (companion.dock_press != null) {
        const bounds = dockBoundsAt(companion.frame_width, companion.frame_height, companionScale());
        if (companion.dragDock(x, y, companionScale(), bounds)) refreshAfterAction(state);
        return true;
    }
    const owned = state.companion_controller.hasPointerCapture() or state.companion_controller.hitAt(x, y) != null;
    if (owned) _ = state.routeCompanionComposerMouseMotion(x, y, dragging);
    return owned;
}

/// Scrolls the brain list or the conversation directly; chrome consumes.
pub fn handleWheel(state: *runtime.AppState, x: f32, y: f32, wheel_y: f32) bool {
    if (!state.isCompanionEnabled()) return false;
    const companion = &state.companion_controller;
    if (needs_view.tabActive() and companion.menu == .none and needs_view.handleWheel(state, x, y, wheel_y)) return true;
    _ = companion.hitAt(x, y) orelse return false;
    if (wheel_y == 0.0) return true;
    const delta = -wheel_y * companionScaled(32.0);
    const geometry = computeGeometry(state, companion.frame_width, companion.frame_height);
    const wheel_geometry = mainViewGeometry(state) orelse geometry;
    if (companion.menu == .none and wheel_geometry.right_panel.w > 0.0 and companion.full_tab == .memory and pointInRect(wheel_geometry.tab_body, x, y)) {
        memory_panel.scrollBy(state, delta);
        state.markDirty();
        return true;
    }
    if (companion.menu == .none and wheel_geometry.right_panel.w > 0.0 and companion.full_tab == .skills and pointInRect(wheel_geometry.tab_body, x, y)) {
        skills_panel.scrollBy(delta);
        refreshAfterKey(state);
        return true;
    }
    if (companion.menu == .none and wheel_geometry.right_panel.w > 0.0 and companion.full_tab == .files and pointInRect(wheel_geometry.tab_body, x, y)) {
        files_panel.scrollBy(delta);
        refreshAfterKey(state);
        return true;
    }
    if (companion.menu == .none and wheel_geometry.right_panel.w > 0.0 and companion.full_tab == .rules and pointInRect(wheel_geometry.tab_body, x, y)) {
        rules_panel.scrollBy(delta);
        refreshAfterAction(state);
        return true;
    }
    if (companion.menu == .none and wheel_geometry.right_panel.w > 0.0 and companion.full_tab == .decisions and pointInRect(wheel_geometry.tab_body, x, y)) {
        delegations_panel.scrollBy(delta);
        refreshAfterKey(state);
        return true;
    }
    if (companion.menu.isSheet()) {
        if (pointInRect(sheetFrame(geometry).viewport, x, y)) {
            companion.sheet.scroll_y = std.math.clamp(companion.sheet.scroll_y + delta, 0.0, companion.sheet.max_scroll);
            refreshAfterAction(state);
        }
        return true;
    }
    if (companion.menu == .live_settings) {
        if (liveSettingsLayout(state, geometry)) |layout| if (pointInRect(layout.voice_list, x, y)) {
            companion.live_voice_scroll_y = std.math.clamp(companion.live_voice_scroll_y + delta, 0.0, companion.live_voice_max_scroll);
            // Row hits move with the list.
            refreshSheetHits(state);
        };
        return true;
    }
    if (companion.menu == .brain) {
        const menu = brainMenuLayout(state, geometry);
        if (pointInRect(menu.list, x, y)) {
            companion.scrollBrain(delta);
            state.markDirty();
        }
        return true;
    }
    if (companion.menu != .none) return true;
    if (state.routeCompanionComposerWheel(x, y, wheel_y)) return true;
    if (companion.view == .schedules and pointInRect(geometry.schedules, x, y)) {
        companion.scrollSchedules(delta);
        state.markDirty();
        return true;
    }
    if (pointInRect(geometry.conversation, x, y)) {
        companion.scrollConversation(delta);
        state.markDirty();
    }
    return true;
}

/// Owns one physical Escape sequence; each press peels one layer.
pub fn handleEscapeKey(state: *runtime.AppState, down: bool) bool {
    if (!state.isCompanionEnabled()) return false;
    const was_open = state.companion_controller.visibility == .sidecar_open;
    const leaving_create = down and state.companion_controller.menu == .create;
    if (!state.companion_controller.handleEscapeKey(down)) return false;
    if (leaving_create) state.remote_companion_sync.cancelCreateSheet(state);
    // With no companion there is nothing behind the Create sheet: close the panel.
    if (leaving_create and state.companion_roster.loaded and state.companion_roster.count == 0) state.companion_controller.collapse();
    if (down and was_open and state.companion_controller.visibility != .sidecar_open) {
        state.blurCompanionComposer();
        state.restoreChatFocusAfterCompanion();
    }
    refreshAfterAction(state);
    return true;
}

pub fn ownsEscapeKey(state: *const runtime.AppState) bool {
    if (needs_view.tabFocused() and state.companion_controller.menu == .none) return false;
    return state.isCompanionEnabled() and state.companion_controller.ownsEscapeKey();
}

pub fn ownsPointerRelease(state: *const runtime.AppState, button: u8) bool {
    if (!state.isCompanionEnabled()) return false;
    if (button == 1 and name_dragging) return true;
    return state.companion_controller.ownsPointerRelease(button);
}

pub fn resetInputCaptures(state: *runtime.AppState) void {
    name_dragging = false;
    state.companion_controller.resetInputCaptures();
}

/// OS cursor over the Companion: an I-beam over selectable conversation or
/// schedule-detail text and the composer, a pointer over controls (schedule
/// rows and their toggle, Run, and delete included), grabbing while the bubble is
/// dragged; the arrow over plain chrome. Null when the Companion is not hit.
pub fn systemCursorAt(state: *runtime.AppState, x: f32, y: f32) ?palette.platform.CursorShape {
    if (chat_find.isOpenForCompanionSidecar()) {
        if (chat_find.systemCursorAt(x, y)) |cursor| return cursor;
    }
    if (!state.isCompanionEnabled()) return null;
    const companion = &state.companion_controller;
    if (companion.dock_press) |press| if (press.dragged) return .grabbing;
    if (companion.text_dragging or name_dragging) return .text;
    if (needs_view.tabActive() and companion.menu == .none) if (needs_view.systemCursorAt(x, y)) |cursor| return cursor;
    if (companion.visibility == .sidecar_open and companion.menu == .none) {
        if (companionMentionPopupWantsPointerAt(state, x, y)) return .pointer;
        if (state.mentionChipWantsPointerAt(.companion, x, y)) return .pointer;
    }
    if (inspectorTabShown(state, .memory) and companion.menu == .none) if (memory_panel.ownsPointer(state)) if (memory_panel.cursorAt(state, inspectorTabBody(state), x, y)) |cursor| return cursor;
    if (inspectorTabShown(state, .skills) and companion.menu == .none and skills_panel.ownsPointer()) if (skills_panel.cursorAt(state, inspectorTabBody(state), x, y)) |cursor| return cursor;
    const action = companion.hitAt(x, y) orelse return null;
    return switch (action) {
        .menu_dismiss, .live_pill, .sheet_backdrop, .sheet_body => .default,
        .sheet_name_field, .rule_field, .decision_field => .text,
        .memory_text => memory_panel.cursorAt(state, inspectorTabBody(state), x, y) orelse .default,
        .skill_text => skills_panel.cursorAt(state, inspectorTabBody(state), x, y) orelse .default,
        .body => if (companion.menu == .none and companion.view == .conversation and conversationMentionHitAt(x, y) != null)
            .pointer
        else if (companion.menu == .none and (overConversationText(state, x, y) or overScheduleText(state, x, y)))
            .text
        else
            .default,
        .panel => composerCursorAt(state, x, y),
        else => .pointer,
    };
}

/// Composer: pointer over its controls (model pill, send), I-beam over the
/// text area, arrow over the rest of the panel.
fn composerCursorAt(state: *runtime.AppState, x: f32, y: f32) palette.platform.CursorShape {
    const companion = &state.companion_controller;
    if (companion.visibility != .sidecar_open) return .default;
    const geometry = computeGeometry(state, companion.frame_width, companion.frame_height);
    if (!pointInRect(composerRect(geometry.footer), x, y)) return .default;
    if (state.companion_composer.hitTest(.{ .x = x, .y = y })) |part| {
        return if (part == .send and (state.companion_composer.send_state == .disabled or state.companion_composer.send_state == .pending)) .default else .pointer;
    }
    return .text;
}

/// True when (x, y) sits on a drawn line of conversation text.
fn overConversationText(state: *runtime.AppState, x: f32, y: f32) bool {
    const companion = &state.companion_controller;
    const conversation = computeGeometry(state, companion.frame_width, companion.frame_height).conversation;
    if (!pointInRect(conversation, x, y)) return false;
    var top = conversationItemTop(state, conversation, 0);
    for (companion.presentation.activity[0..companion.presentation.activity_count]) |*item| {
        const height = conversationItemHeight(state, item, conversation);
        defer top += height;
        if (height <= 0.0 or y < top or y >= top + height) continue;
        const layout = itemTextLayout(state, item, conversation, top);
        for (layout.lines[0..layout.count]) |line| {
            const w = text_measure.textWidth(line.role, line.font, line.text) + line.font * 0.5;
            if (x >= line.x and x <= line.x + w and y >= line.y and y < line.y + line.h) return true;
        }
        return false;
    }
    return false;
}

pub fn hitAt(state: *const runtime.AppState, x: f32, y: f32) ?controller.HitAction {
    if (!state.isCompanionEnabled()) return null;
    return state.companion_controller.hitAt(x, y);
}

/// Renders the Companion above panes and below true modals. Opening slides
/// the panel in and fades the dock out; closing reverses it. Reduced motion
/// ("Companion" under Settings → Reduce motion) snaps instead.
pub fn render(state: *runtime.AppState, width: f32, height: f32) void {
    companion_mention_hits = .{};
    conversation_mention_hit_count = 0;
    if (!state.isCompanionEnabled()) return;
    rules_panel.beginFrame();
    delegations_panel.beginFrame();
    const companion = &state.companion_controller;
    const opening = companion.visibility == .sidecar_open;
    const duration: i64 = if (state.app_config.reduced_motion.companion) 0 else if (opening) OPEN_MS else CLOSE_MS;
    companion.stepTransition(@intCast(@divTrunc(profiler.nowNs(), std.time.ns_per_ms)), duration);
    const geometry = computeGeometry(state, width, height);
    // Ease out in both directions so each starts quickly and lands softly.
    const progress = companion.panel_progress;
    // Settings is a modal drawer: the open panel steps back to its dock
    // bubble (under the settings scrim) so only one foreground surface
    // competes for attention. Its state is untouched and it returns when
    // settings closes.
    const settings_over = state.settings_controller.modal_visible;
    if (!settings_over) if (mainViewGeometry(state)) |main| renderMainView(state, main);
    const shown = if (settings_over) 0.0 else if (opening) theme.easeOutCubic(progress) else 1.0 - theme.easeOutCubic(1.0 - progress);
    if (shown < 1.0) {
        const start = transformMark(state);
        if (floatingDockVisible(state)) renderDock(state, geometry);
        if (shown == 0.0) {
            // Live voice started from the keybind: the call pill by the bubble.
            renderLivePill(state, geometry);
            if (companion.menu == .live_settings) renderLiveSettings(state, geometry) else if (!settings_over) renderLivePillTooltip(state, geometry);
            if (!settings_over and floatingDockVisible(state)) renderDockTooltip(state, geometry);
        }
        if (shown > 0.0 and floatingDockVisible(state)) transformSince(state, start, 1.0 - shown, 0.0, 6.0 * companionScale() * shown, null);
    }
    if (shown > 0.0) {
        const start = transformMark(state);
        renderPanel(state, geometry);
        if (shown < 1.0) transformSince(state, start, shown, PANEL_SLIDE * companionScale() * (1.0 - shown), 0.0, geometry.window);
    }
}

const TransformMark = struct { commands: usize, runs: usize };

fn transformMark(state: *runtime.AppState) TransformMark {
    return .{ .commands = state.palette_overlay_batch.commands.items.len, .runs = state.palette_overlay_batch.text_runs.items.len };
}

/// Fades and shifts everything queued since `mark` (shapes, text, and their
/// clips) so one surface can animate as a unit.
/// Commands covering `pinned` (the window scrim) fade but stay in place.
fn transformSince(state: *runtime.AppState, mark: TransformMark, alpha: f32, dx: f32, dy: f32, pinned: ?palette.Rect) void {
    const batch = &state.palette_overlay_batch;
    for (batch.commands.items[mark.commands..]) |*command| {
        command.color.a *= alpha;
        if (command.border_color) |*border| border.a *= alpha;
        if (pinned) |rect| if (command.rect.x <= rect.x and command.rect.w >= rect.w) continue;
        command.rect.x += dx;
        command.rect.y += dy;
        inline for (.{ "p0", "p1", "p2" }) |name| {
            @field(command, name).x += dx;
            @field(command, name).y += dy;
        }
        if (command.clip) |*clip| {
            clip.x += dx;
            clip.y += dy;
        }
    }
    for (batch.text_runs.items[mark.runs..]) |*run| {
        run.color.a *= alpha;
        run.x += dx;
        run.y += dy;
        if (run.clip) |*clip| {
            clip.x += dx;
            clip.y += dy;
        }
    }
}

// ---- geometry --------------------------------------------------------------

pub fn computeGeometry(state: *runtime.AppState, width: f32, height: f32) Geometry {
    return computeGeometryAt(state, width, height, companionScale());
}

/// Bottom edge of the floating (not expanded) panel. It stops above the
/// focused chat composer it would otherwise cover, so the composer's send /
/// stop button and its footer chips stay visible and clickable. Uses the
/// composer rects painted this frame (the workspace paints before the
/// Companion); with no live composer under the panel, or too little room
/// above it, the panel keeps its full height.
fn floatingPanelBottom(state: *const runtime.AppState, window_h: f32, panel_x: f32, inset: f32, top_y: f32, s: f32) f32 {
    const full = window_h - inset;
    const composer = &state.composer_controller;
    if (!composer.toolbar_overlay_valid or !composer.input_bounds_valid) return full;
    // The composer ends left of the panel: nothing to uncover.
    if (composer.input_max[0] <= panel_x or composer.input_min[1] >= full) return full;
    var top = composer.input_min[1];
    for ([_]palette.Rect{ composer.toolbar_directory_rect, composer.toolbar_runtime_rect }) |chip| {
        if (chip.w <= 0.0 or chip.h <= 0.0 or chip.x + chip.w <= panel_x) continue;
        top = @min(top, chip.y);
    }
    const bottom = top - COMPOSER_GUTTER * s;
    if (bottom - top_y < PANEL_MIN_ABOVE_COMPOSER * s) return full;
    return @min(bottom, full);
}

/// Bottom of the workspace's pane header row (title plus Commit / folder /
/// split / more actions), in window coordinates. `layout.renderRoot` sets it
/// each frame before rendering the Companion so the floating panel starts
/// below those actions instead of covering them. Zero means no header.
pub var pane_header_bottom: f32 = 0.0;

/// The workspace pane area left of an open right side panel, in window
/// coordinates (zero-sized until `layout.renderRoot` sets it each frame).
/// The open panel docks at its right edge; expanded, it fills it.
pub var pane_area: palette.Rect = .{};
/// The floating panel never narrows below this beside a side panel.
const PANEL_MIN_WIDTH: f32 = 300.0;
/// Panes keep at least this width beside the docked panel; narrower windows
/// fall back to the floating panel over the panes.
const DOCK_MIN_PANE_WIDTH: f32 = 480.0;

/// Width the pane area gives up to the docked Companion column at its right
/// edge, or zero while the panel is closed, expanded, stepped back behind
/// Settings, or the panes would get too narrow. `panes` is the pane area left
/// of the right side panel; callers lay panes out in
/// `panes.w - paneReserve(state, panes)` so the order reads
/// [panes][companion][right panel] and the panel never covers a transcript.
pub fn paneReserve(state: *const runtime.AppState, panes: palette.Rect) f32 {
    const rail = mainRailWidth(state, panes);
    if (rail > 0.0) return rail;
    if (!dockedColumnActive(state, panes)) return 0.0;
    return dockedColumnWidth();
}

fn dockedColumnWidth() f32 {
    return PANEL_WIDTH * companionScale();
}

fn dockedColumnActive(state: *const runtime.AppState, panes: palette.Rect) bool {
    if (panes.w <= 0.0 or panes.h <= 0.0) return false;
    if (!state.isCompanionEnabled()) return false;
    const companion = &state.companion_controller;
    if (companion.visibility != .sidecar_open or companion.expanded) return false;
    if (state.settings_controller.modal_visible) return false;
    // The main view's rail owns that column; the sidecar floats over it.
    if (state.companionMainViewActive()) return false;
    return panes.w - dockedColumnWidth() >= DOCK_MIN_PANE_WIDTH * companionScale();
}

/// Window area the Companion currently occupies (the open panel, else its
/// dock bubble), or null while it is disabled. Toasts keep clear of it.
pub fn occupiedRect(state: *runtime.AppState, width: f32, height: f32) ?palette.Rect {
    if (!state.isCompanionEnabled()) return null;
    const geometry = computeGeometry(state, width, height);
    const open = state.companion_controller.visibility == .sidecar_open and !state.settings_controller.modal_visible;
    return if (open) geometry.panel else geometry.dock;
}

/// Horizontal clearance (in pixels) the composer's trailing outside footer pill
/// (`Local ▾`) needs on the right so it never collides with the collapsed
/// floating Companion dock when the sidebar is hidden or collapsed.
pub fn floatingDockRightReserve(state: *runtime.AppState, composer_rect: palette.Rect) f32 {
    if (!floatingDockVisible(state)) return 0.0;
    const width = state.companion_controller.frame_width;
    const height = state.companion_controller.frame_height;
    if (width <= 0.0 or height <= 0.0) return 0.0;
    const s = companionScale();
    const dock = computeGeometry(state, width, height).dock;
    const strip_bottom = composer_rect.y + composer_rect.h;
    const strip_top = strip_bottom - 44.0 * s;
    if (dock.y >= strip_bottom + 4.0 * s or dock.y + dock.h <= strip_top) return 0.0;
    const gap = 12.0 * s;
    const composer_right = composer_rect.x + composer_rect.w;
    if (dock.x >= composer_right + gap) return 0.0;
    if (dock.x + dock.w <= composer_rect.x + composer_rect.w * 0.45) return 0.0;
    return @max(composer_right - (dock.x - gap), 0.0);
}

fn paneAreaRight(window_w: f32) f32 {
    if (pane_area.w <= 0.0) return window_w;
    return @min(pane_area.x + pane_area.w, window_w);
}

/// Top edge of the floating panel: under the pane header row with a small
/// gap, or the plain window inset when that would leave too short a panel.
fn floatingPanelTop(window_h: f32, inset: f32, s: f32) f32 {
    if (pane_header_bottom <= 0.0) return inset;
    const top = pane_header_bottom + PANEL_HEADER_GAP * s;
    if (window_h - inset - top < PANEL_MIN_ABOVE_COMPOSER * s) return inset;
    return @max(top, inset);
}

fn computeGeometryAt(state: *runtime.AppState, width: f32, height: f32, s: f32) Geometry {
    const companion = &state.companion_controller;
    const window: palette.Rect = .{ .x = 0.0, .y = 0.0, .w = @max(width, 0.0), .h = @max(height, 0.0) };

    // Dock: a draggable character bubble. It grows into a pill with one line
    // of text only when something needs the user, extending toward the
    // window's middle so the bubble itself never jumps.
    const bubble_size = @min(DOCK_BUBBLE * s, @min(window.w, window.h));
    const bounds = dockBoundsAt(window.w, window.h, s);
    const dock_bubble: palette.Rect = .{
        .x = @max(window.w - (DOCK_EDGE_MARGIN + std.math.clamp(companion.dock_right, 0.0, bounds.max_right)) * s - bubble_size, 0.0),
        .y = @max(window.h - (DOCK_EDGE_MARGIN + std.math.clamp(companion.dock_bottom, 0.0, bounds.max_bottom)) * s - bubble_size, 0.0),
        .w = bubble_size,
        .h = bubble_size,
    };
    const text_w: f32 = if (dockShowsText(state))
        @min(@min(text_measure.textWidth(.ui_bold, DOCK_TEXT_FONT * s, dockStatus(state).text), DOCK_TEXT_MAX * s), @max(window.w - bubble_size - DOCK_TEXT_PAD * 2.0 * s, 0.0))
    else
        0.0;
    var dock = dock_bubble;
    var dock_text: palette.Rect = .{ .x = dock_bubble.x, .y = dock_bubble.y };
    if (text_w > 0.0) {
        const pill_w = bubble_size + text_w + DOCK_TEXT_PAD * 1.5 * s;
        const extend_left = dock_bubble.x + bubble_size * 0.5 > window.w * 0.5;
        dock.w = pill_w;
        dock.x = if (extend_left) dock_bubble.x + bubble_size - pill_w else dock_bubble.x;
        dock.x = std.math.clamp(dock.x, 0.0, @max(window.w - pill_w, 0.0));
        dock_text = .{
            .x = if (extend_left) dock.x + DOCK_TEXT_PAD * s else dock_bubble.x + bubble_size + DOCK_TEXT_PAD * 0.5 * s,
            .y = dock.y,
            .w = text_w,
            .h = dock.h,
        };
    }
    const avatar_inset = DOCK_AVATAR_INSET * s;
    const dock_avatar: palette.Rect = .{ .x = dock_bubble.x + avatar_inset, .y = dock_bubble.y + avatar_inset, .w = @max(bubble_size - avatar_inset * 2.0, 0.0), .h = @max(bubble_size - avatar_inset * 2.0, 0.0) };

    // Panel: right-side column, full height. Expanded, it covers the whole
    // workspace area beside the sidebar, like a full chat screen.
    // Expanded, it fills the workspace area edge to edge like a pane: no inset,
    // no floating chrome (see `renderPanel`).
    const inset = if (companion.expanded) 0.0 else @min(PANEL_INSET * s, @min(window.w, window.h) * 0.5);
    // Both forms stay inside the pane area: left of an open right side panel
    // (they never overlap its rows) and, expanded, right of the sidebar.
    const area_right = paneAreaRight(window.w);
    const area_left = @max(companion.workspace_left, 0.0);
    const expanded_w = area_right - area_left;
    const floating_w = @min(PANEL_WIDTH * s, @max(area_right - area_left - inset * 2.0, PANEL_MIN_WIDTH * s));
    const panel_w = @max(@min(if (companion.expanded) @max(expanded_w, PANEL_MIN_WIDTH * s) else floating_w, area_right - inset * 2.0), 0.0);
    const panel_x = @max(area_right - inset - panel_w, 0.0);
    const panel_top = if (companion.expanded) inset else floatingPanelTop(window.h, inset, s);
    const panel_bottom = if (companion.expanded) window.h - inset else floatingPanelBottom(state, window.h, panel_x, inset, panel_top, s);
    // Docked: a flush, full-height column at the pane area's right edge
    // that the panes reflow around (see `paneReserve`).
    const docked = dockedColumnActive(state, pane_area);
    const panel: palette.Rect = if (docked) .{
        .x = pane_area.x + pane_area.w - dockedColumnWidth(),
        .y = pane_area.y,
        .w = dockedColumnWidth(),
        .h = pane_area.h,
    } else .{ .x = panel_x, .y = panel_top, .w = panel_w, .h = @max(panel_bottom - panel_top, 0.0) };
    const full = companion.expanded and !docked;
    const header: palette.Rect = .{ .x = panel.x, .y = panel.y, .w = panel.w, .h = @min(@as(f32, if (full) FULL_HEADER_HEIGHT else HEADER_HEIGHT) * s, panel.h) };
    const right_panel_on = full and panel.w - RIGHT_PANEL_WIDTH * s >= CREW_COLUMN_MIN_CONTENT * s;
    // Crew placement: stacked above the conversation, or, when expanded with
    // room to spare, in a right-hand column beside the body and composer so
    // the conversation keeps its full height, centered in what is left.
    const schedules_view = companion.view == .schedules;
    // In the main view with its right panel, crew and needs-you live in tabs.
    const has_crew = !schedules_view and !right_panel_on and companion.crew_count > 0;
    const side_crew = has_crew and companion.expanded and panel.w - CREW_COLUMN_WIDTH * s >= CREW_COLUMN_MIN_CONTENT * s;
    const column_w: f32 = if (right_panel_on) RIGHT_PANEL_WIDTH * s else if (side_crew) CREW_COLUMN_WIDTH * s else 0.0;
    const content: palette.Rect = .{ .x = panel.x, .y = panel.y, .w = panel.w - column_w, .h = panel.h };
    const crew_column: palette.Rect = if (side_crew or right_panel_on) .{
        .x = content.x + content.w,
        .y = header.y + header.h,
        .w = column_w,
        .h = @max(panel.y + panel.h - header.y - header.h, 0.0),
    } else .{};
    const footer_h = @min(FOOTER_HEIGHT * s, @max(panel.h - header.h, 0.0));
    const footer: palette.Rect = .{ .x = content.x, .y = panel.y + panel.h - footer_h, .w = content.w, .h = footer_h };

    const button = HEADER_BUTTON * s;
    const button_y = header.y + (header.h - button) * 0.5;
    const close_button: palette.Rect = .{ .x = header.x + header.w - 12.0 * s - button, .y = button_y, .w = button, .h = button };
    // The main view folds "+" and the clock into "⋯" and the Routines tab.
    const new_button: palette.Rect = if (full) .{ .x = close_button.x, .y = button_y } else .{ .x = close_button.x - 6.0 * s - button, .y = button_y, .w = button, .h = button };
    const schedules_button: palette.Rect = if (full) .{ .x = close_button.x, .y = button_y } else .{ .x = new_button.x - 6.0 * s - button, .y = button_y, .w = button, .h = button };
    const expand_button: palette.Rect = .{ .x = (if (full) close_button.x else schedules_button.x) - 6.0 * s - button, .y = button_y, .w = button, .h = button };
    const live_button: palette.Rect = .{ .x = expand_button.x - 6.0 * s - button, .y = button_y, .w = button, .h = button };
    const search_button: palette.Rect = if (full) .{ .x = live_button.x, .y = button_y } else .{ .x = live_button.x - 6.0 * s - button, .y = button_y, .w = button, .h = button };
    var full_controls = FullControls{};
    if (full) full_controls = fullHeaderControls(state, live_button.x - 10.0 * s, button_y, button, s);
    const switcher = companion.identity.count > 1;
    const switcher_anchor_x = if (full) live_button.x else search_button.x;
    const next_button: palette.Rect = if (switcher) .{ .x = switcher_anchor_x - 10.0 * s - button, .y = button_y, .w = button, .h = button } else .{};
    const prev_button: palette.Rect = if (switcher) .{ .x = next_button.x - 2.0 * s - button, .y = button_y, .w = button, .h = button } else .{};
    const avatar: palette.Rect = if (full) .{ .x = header.x + 16.0 * s, .y = header.y + 10.0 * s, .w = 62.0 * s, .h = 64.0 * s } else .{ .x = header.x + 12.0 * s, .y = header.y + 9.0 * s, .w = 44.0 * s, .h = 46.0 * s };
    const text_x = avatar.x + avatar.w + 10.0 * s;
    const text_right = (if (full) full_controls.left else if (switcher) prev_button.x else search_button.x) - 8.0 * s;
    // One row, vertically centred on the avatar: the name with its menu
    // caret. The model lives in the composer's model chip (like the chat
    // composer), so the header no longer repeats it in a truncated chip.
    const row_h = @as(f32, if (full) 28.0 else 24.0) * s;
    const row_y = if (full) header.y + 14.0 * s else header.y + (header.h - row_h) * 0.5;
    const row_w = @max(text_right - text_x, 0.0);
    const name_w = @min(text_measure.textWidth(.ui_bold, @as(f32, if (full) 19.0 else 15.0) * s, companion.identity.name.slice()) + 22.0 * s, row_w);
    const name_button: palette.Rect = .{ .x = text_x - 4.0 * s, .y = row_y, .w = name_w + 4.0 * s, .h = row_h };

    // Body stack between header and footer: inbox, crew, conversation, approval.
    // The schedules view takes the inbox, crew, and conversation's place.
    var top = header.y + header.h;
    var bottom = footer.y;
    // Sections share the capped, centered reading column of the conversation.
    const inner_w = @min(@max(content.w - CONTENT_INSET * 2.0 * s, 0.0), theme.scaledUi(READING_MAX_CSS));
    const inner_x = content.x + @max((content.w - inner_w) * 0.5, 0.0);

    const active_crew_counts = companion.activeCrewCounts();
    const has_crew_strip = !schedules_view and active_crew_counts.totalActive() > 0;
    const crew_strip_total_h: f32 = if (has_crew_strip) (CREW_STRIP_H + CREW_STRIP_GAP) * s else 0.0;
    const crew_strip: palette.Rect = if (has_crew_strip) .{
        .x = inner_x,
        .y = bottom - crew_strip_total_h,
        .w = inner_w,
        .h = CREW_STRIP_H * s,
    } else .{};
    bottom -= crew_strip_total_h;

    const approval_h: f32 = if (companion.presentation.has_approval) APPROVAL_HEIGHT * s else 0.0;
    const approval: palette.Rect = .{ .x = inner_x, .y = bottom - approval_h, .w = inner_w, .h = @max(approval_h - 8.0 * s, 0.0) };
    bottom -= approval_h;
    const error_h: f32 = if (errorMessage(state).len > 0) ERROR_STRIP_HEIGHT * s else 0.0;
    const error_strip: palette.Rect = .{ .x = inner_x, .y = bottom - error_h, .w = inner_w, .h = @max(error_h - 6.0 * s, 0.0) };
    bottom -= error_h;
    const recap_h: f32 = if (companion.recap_available) RECAP_HEIGHT * s else 0.0;
    const recap: palette.Rect = .{ .x = inner_x, .y = bottom - recap_h, .w = inner_w, .h = @max(recap_h - 8.0 * s, 0.0) };
    bottom -= recap_h;

    const inbox_rows = if (schedules_view or right_panel_on) 0 else @min(companion.inbox_count, MAX_INBOX_ROWS_SHOWN);
    const inbox_h: f32 = if (inbox_rows == 0) 0.0 else (SECTION_TITLE_HEIGHT + @as(f32, @floatFromInt(inbox_rows)) * (INBOX_ROW_HEIGHT + ROW_GAP) + 6.0) * s;
    const inbox: palette.Rect = .{ .x = inner_x, .y = top + 8.0 * s, .w = inner_w, .h = @min(inbox_h, @max(bottom - top - 8.0 * s, 0.0)) };
    if (inbox_h > 0.0) top = inbox.y + inbox.h;
    const crew_h: f32 = if (has_crew) crewSectionHeight(state, s) else 0.0;
    var crew: palette.Rect = .{};
    if (side_crew) {
        const pad = CREW_COLUMN_PAD * s;
        crew = .{ .x = crew_column.x + pad, .y = crew_column.y + 10.0 * s, .w = @max(crew_column.w - pad * 2.0, 0.0), .h = @min(crew_h, @max(crew_column.h - 20.0 * s, 0.0)) };
    } else if (has_crew) {
        // The header always fits; an open list takes at most a share of the body.
        const available = @max(bottom - top - 8.0 * s, 0.0);
        const cap = @min(@max(available * CREW_STACK_MAX_SHARE, CREW_HEADER_HEIGHT * s), available);
        crew = .{ .x = inner_x, .y = top + 8.0 * s, .w = inner_w, .h = @min(crew_h, cap) };
        top = crew.y + crew.h;
    }
    // A clear 12px gutter under the header divider: scrolled text clips
    // (and fades) there instead of appearing to slide under the header.
    const body_gap = BODY_TOP_GAP * s;
    const body: palette.Rect = .{ .x = content.x, .y = top + body_gap, .w = content.w, .h = @max(bottom - top - body_gap, 0.0) };
    const conversation: palette.Rect = if (schedules_view) .{ .x = body.x, .y = body.y } else body;
    const tab_body: palette.Rect = if (right_panel_on) fullTabBody(state, crew_column, s) else .{};
    // The Routines tab hosts the schedules list (same rows, hits, and detail).
    const schedules: palette.Rect = if (schedules_view) body else if (right_panel_on and companion.full_tab == .routines) routinesListRect(state, tab_body, s) else .{ .x = body.x, .y = body.y };

    return .{
        .window = window,
        .dock = dock,
        .dock_bubble = dock_bubble,
        .dock_avatar = dock_avatar,
        .dock_text = dock_text,
        .panel = panel,
        .docked = docked,
        .header = header,
        .avatar = avatar,
        .name_button = name_button,
        .prev_button = prev_button,
        .next_button = next_button,
        .new_button = new_button,
        .schedules_button = schedules_button,
        .expand_button = expand_button,
        .live_button = live_button,
        .search_button = search_button,
        .close_button = close_button,
        .inbox = inbox,
        .crew = crew,
        .crew_strip = crew_strip,
        .crew_column = crew_column,
        .conversation = conversation,
        .schedules = schedules,
        .approval = approval,
        .error_strip = error_strip,
        .recap = recap,
        .footer = footer,
        .full = full,
        .scope_button = full_controls.scope,
        .brain_button = full_controls.brain,
        .budget_meter = full_controls.budget,
        .more_button = full_controls.more,
        .right_panel = if (right_panel_on) crew_column else .{},
        .tabs = if (right_panel_on) fullTabRects(state, crew_column, s) else @as([FULL_TAB_COUNT]palette.Rect, @splat(.{})),
        .tab_body = tab_body,
    };
}

const FullControls = struct {
    scope: palette.Rect = .{},
    brain: palette.Rect = .{},
    budget: palette.Rect = .{},
    more: palette.Rect = .{},
    /// Left edge of the group (where the name area ends).
    left: f32 = 0.0,
};

/// Full header controls (R3/R4): only "⋯" by default. Scope and brain live
/// in that menu; "Show workspace scope in companion header" brings the scope
/// pill back beside it. There is no budget UI on desktop (R4).
fn fullHeaderControls(state: *runtime.AppState, right: f32, y: f32, button: f32, s: f32) FullControls {
    var controls: FullControls = .{};
    controls.more = .{ .x = right - button, .y = y, .w = button, .h = button };
    controls.left = controls.more.x;
    if (state.app_config.companion_header_details) {
        const scope_w = text_measure.textWidth(.ui_bold, 12.0 * s, scopeLabel(state)) + 38.0 * s;
        controls.scope = .{ .x = controls.more.x - 8.0 * s - scope_w, .y = y, .w = scope_w, .h = button };
        controls.left = controls.scope.x;
    }
    return controls;
}

/// Where scope and brain popovers anchor: their header pill when shown,
/// else the "⋯" button they were opened from.
fn scopeAnchor(geometry: Geometry) palette.Rect {
    return if (geometry.scope_button.w > 0.0) geometry.scope_button else geometry.more_button;
}

/// "↔ All workspaces" or "↔ N workspaces".
fn scopeLabel(state: *runtime.AppState) []const u8 {
    const active = state.companion_roster.activeConst() orelse return "↔ All workspaces";
    if (active.scope == .all) return "↔ All workspaces";
    const count = active.scopeWorkspaceIds().len;
    return if (count == 1) "↔ 1 workspace" else framePrint(state, "↔ {d} workspaces", .{count});
}

fn fullTabLabel(state: *runtime.AppState, tab: controller.FullTab) []const u8 {
    _ = state;
    return tab.label();
}

/// The Needs-you tab's count badge text, or "" without cards.
fn fullTabBadge(state: *runtime.AppState, tab: controller.FullTab) []const u8 {
    if (tab != .needs_you) return "";
    const count = fullNeedsYouCount(state);
    return if (count > 0) framePrint(state, "{d}", .{count}) else "";
}

fn tabBadgeWidth(state: *runtime.AppState, tab: controller.FullTab, s: f32) f32 {
    const badge = fullTabBadge(state, tab);
    if (badge.len == 0) return 0.0;
    return @max(text_measure.textWidth(.ui_bold, 10.5 * s, badge) + 10.0 * s, 17.0 * s) + 6.0 * s;
}

/// Needs-you items a remote active companion's host reports while this
/// client can't list them.
pub const RemoteNeedsYou = struct { count: usize, host: []const u8 };

pub fn remoteNeedsYouElsewhere(state: *const runtime.AppState) ?RemoteNeedsYou {
    const active = state.companion_roster.activeConst() orelse return null;
    const count = active.needs_you + active.questions_open;
    if (!active.is_remote or count == 0) return null;
    return .{ .count = count, .host = active.hostLabelSlice() };
}

/// What needs the user from the active companion, wherever it lives.
pub fn fullNeedsYouCount(state: *runtime.AppState) usize {
    const active = state.companion_roster.activeConst() orelse return needs_view.humanCount(state, null);
    return needs_view.ownerCount(state, companionOwner(active));
}

/// Underlined tabs across the top of the right panel, wrapping when narrow.
fn fullTabRects(state: *runtime.AppState, column: palette.Rect, s: f32) [FULL_TAB_COUNT]palette.Rect {
    var rects: [FULL_TAB_COUNT]palette.Rect = undefined;
    const pad = RAIL_PAD * s;
    var x = column.x + pad - 8.0 * s;
    var y = column.y + 8.0 * s;
    for (std.enums.values(controller.FullTab), 0..) |tab, index| {
        if (!fullTabShown(tab)) {
            // R9: Rules hides when the daemon has no rules or commitments.
            rects[index] = .{ .x = x, .y = y, .w = 0.0, .h = FULL_TAB_H * s };
            continue;
        }
        const w = text_measure.textWidth(.ui_bold, FULL_TAB_FONT * s, fullTabLabel(state, tab)) + tabBadgeWidth(state, tab, s) + 16.0 * s;
        if (x + w > column.x + column.w - pad + 8.0 * s and x > column.x + pad) {
            x = column.x + pad - 8.0 * s;
            y += FULL_TAB_H * s;
        }
        rects[index] = .{ .x = x, .y = y, .w = w, .h = FULL_TAB_H * s };
        x += w + 2.0 * s;
    }
    return rects;
}

fn fullTabShown(tab: controller.FullTab) bool {
    return tab != .rules or !rules_panel.tabHidden();
}

/// Bottom of the tab strip (its hairline).
fn fullTabStripBottom(state: *runtime.AppState, column: palette.Rect, s: f32) f32 {
    const tabs = fullTabRects(state, column, s);
    return tabs[FULL_TAB_COUNT - 1].y + FULL_TAB_H * s;
}

fn fullTabBody(state: *runtime.AppState, column: palette.Rect, s: f32) palette.Rect {
    const top = fullTabStripBottom(state, column, s) + 14.0 * s;
    const pad = RAIL_PAD * s;
    return .{ .x = column.x + pad, .y = top, .w = @max(column.w - pad * 2.0, 0.0), .h = @max(column.y + column.h - top - pad, 0.0) };
}

/// How far (logical units) the bubble may sit from the right/bottom edges.
fn dockBoundsAt(width: f32, height: f32, s: f32) controller.DockBounds {
    const scale = @max(s, 0.01);
    return .{
        .max_right = @max(width / scale - DOCK_BUBBLE - DOCK_EDGE_MARGIN * 2.0, 0.0),
        .max_bottom = @max(height / scale - DOCK_BUBBLE - DOCK_EDGE_MARGIN * 2.0, 0.0),
    };
}

/// Text rides along only for things the user must act on; everything else
/// is a quiet badge on the bubble.
fn dockShowsText(state: *runtime.AppState) bool {
    return switch (dockStatus(state).tone) {
        .attention, .failure, .live => true,
        .quiet, .busy => false,
    };
}

fn composerRect(footer: palette.Rect) palette.Rect {
    const s = companionScale();
    if (footer.w < 180.0 * s or footer.h < 70.0 * s) return .{ .x = footer.x, .y = footer.y };
    // Capped like the reading column so an expanded panel keeps a chat-width composer.
    const w = @min(footer.w - 24.0 * s, theme.scaledUi(READING_MAX_CSS) + 24.0 * s);
    // Crisp chrome: each edge lands on a whole device pixel. The composer
    // draws its frame, text and toolbar straight from these bounds, so a
    // fractional rect at 1.25x left the rounded border and its contents off
    // the pixel grid (the chat composer's frame is snapped the same way).
    return snappedRect(.{ .x = footer.x + (footer.w - w) * 0.5, .y = footer.y + 10.0 * s, .w = w, .h = footer.h - 22.0 * s });
}

/// Open crew lines for the current time (auto-tidy reads the clock).
fn crewLinesNow(state: *runtime.AppState) controller.CrewLines {
    return state.companion_controller.crewLines(platform_runtime.unixTimestampMs());
}

/// Summary header plus every open line; geometry caps what is shown.
fn crewSectionHeight(state: *runtime.AppState, s: f32) f32 {
    const count: f32 = @floatFromInt(crewLinesNow(state).count);
    return (CREW_HEADER_HEIGHT + count * (CREW_LINE_HEIGHT + CREW_LINE_GAP)) * s;
}

fn crewHeaderRect(section: palette.Rect) palette.Rect {
    return .{ .x = section.x, .y = section.y, .w = section.w, .h = @min(CREW_HEADER_HEIGHT * companionScale(), section.h) };
}

fn crewLineRect(section: palette.Rect, index: usize) palette.Rect {
    const s = companionScale();
    return .{
        .x = section.x,
        .y = section.y + (CREW_HEADER_HEIGHT + @as(f32, @floatFromInt(index)) * (CREW_LINE_HEIGHT + CREW_LINE_GAP)) * s,
        .w = section.w,
        .h = CREW_LINE_HEIGHT * s,
    };
}

/// Lines past the section's (capped) height are neither drawn nor hit.
fn crewLineFits(section: palette.Rect, line: palette.Rect) bool {
    return line.y + line.h <= section.y + section.h + 1.0;
}

const CREW_CLEAR_LABEL = "Clear done";

/// "Clear done" button at the right end of the done fold.
fn crewClearButton(line: palette.Rect) palette.Rect {
    const s = companionScale();
    const w = text_measure.textWidth(.ui_bold, 10.5 * s, CREW_CLEAR_LABEL) + 16.0 * s;
    const h = 20.0 * s;
    return .{ .x = line.x + line.w - w - 6.0 * s, .y = line.y + (line.h - h) * 0.5, .w = w, .h = h };
}

fn rowRect(section: palette.Rect, index: usize, row_h: f32) palette.Rect {
    const s = companionScale();
    return .{
        .x = section.x,
        .y = section.y + SECTION_TITLE_HEIGHT * s + @as(f32, @floatFromInt(index)) * (row_h + ROW_GAP) * s,
        .w = section.w,
        .h = row_h * s,
    };
}

fn approvalButtons(card: palette.Rect) [2]palette.Rect {
    const s = companionScale();
    const w = 84.0 * s;
    const h = 28.0 * s;
    const y = card.y + card.h - h - 10.0 * s;
    const approve: palette.Rect = .{ .x = card.x + card.w - 12.0 * s - w, .y = y, .w = w, .h = h };
    const deny: palette.Rect = .{ .x = approve.x - 8.0 * s - w, .y = y, .w = w, .h = h };
    return .{ deny, approve };
}

// ---- hits -------------------------------------------------------------------

fn registerHits(state: *runtime.AppState, geometry: Geometry) void {
    const companion = &state.companion_controller;
    companion.clearHits();
    const main_view = mainViewGeometry(state);
    _ = releaseHiddenInspectorInput(state);
    if (state.companionMainViewActive() and main_view == null) {
        companion.main_stop_count = 0;
        companion.main_focus = null;
        companion.main_focus_visible = false;
    }
    if (main_view) |main| registerMainViewHits(state, main);
    defer if (main_view) |main| if (companion.visibility != .sidecar_open) registerMainViewMenuHits(state, main);
    switch (companion.visibility) {
        .collapsed_chip => {
            if (floatingDockVisible(state)) companion.addHit(geometry.dock, .open);
            // Live started from the keybind keeps its call pill by the bubble.
            if (companion.menu == .live_settings) registerLiveSettingsHits(state, geometry) else registerLivePillHits(state, geometry);
        },
        .sidecar_open => if (companion.menu.isSheet()) {
            // A sheet is modal over the panel: only its controls take input.
            sheetPass(state, geometry, .hits);
        } else {
            if (!geometry.full) companion.main_stop_count = 0;
            companion.addHit(geometry.panel, .panel);
            companion.addHit(geometry.conversation, .body);
            // R8: the compact status toggles the running turn's tool rows.
            addTabHit(companion, liveStatusRect(state, geometry), .live_status, 0);
            companion.addHit(geometry.name_button, .companion_menu);
            companion.addHit(geometry.avatar, .companion_menu);
            if (companion.identity.count > 1) {
                companion.addHit(geometry.prev_button, .switch_prev);
                companion.addHit(geometry.next_button, .switch_next);
            }
            // "+" starts a fresh conversation (the daemon archives the old one);
            // adding a whole new companion lives in the companion menu.
            companion.addHit(geometry.new_button, .menu_new_conversation);
            companion.addHit(geometry.schedules_button, .schedules_view);
            companion.addHit(geometry.expand_button, .toggle_expand);
            companion.addHit(geometry.live_button, .live_toggle);
            companion.addHit(geometry.search_button, .search_toggle);
            companion.addHit(geometry.close_button, .collapse);
            // While the companion speaks, clicking it cuts the reply off.
            if (liveSpeaking(state)) companion.addHit(geometry.avatar, .live_interrupt);
            for (0..@min(companion.inbox_count, MAX_INBOX_ROWS_SHOWN)) |index| {
                const row = rowRect(geometry.inbox, index, INBOX_ROW_HEIGHT);
                if (row.y + row.h <= geometry.inbox.y + geometry.inbox.h + 1.0) companion.addIndexedHit(row, .inbox_open, index);
            }
            registerCrewHits(state, geometry);
            if (companion.view == .schedules or routinesTabShown(state, geometry)) registerScheduleHits(state, geometry);
            if (geometry.full) registerFullViewHits(state, geometry);
            registerSkillHits(state, geometry);
            registerCrewStripHits(state, geometry);
            if (companion.view == .conversation and companion.presentation.activity_count == 0) {
                const layout = emptyStateLayout(geometry.conversation);
                for (layout.suggestions, 0..) |rect, index| {
                    if (rectInside(rect, geometry.conversation)) companion.addIndexedHit(rect, .suggestion, index);
                }
            }
            if (companion.recap_available) companion.addHit(geometry.recap, .recap);
            if (companion.presentation.has_approval and geometry.approval.h > 0.0) {
                const buttons = approvalButtons(geometry.approval);
                companion.addHit(buttons[0], .deny);
                companion.addHit(buttons[1], .approve);
            }
            // The call pill floats over the conversation; menus stack above it.
            if (companion.menu != .live_settings) registerLivePillHits(state, geometry);
            switch (companion.menu) {
                .none => {},
                .companions => registerCompanionMenuHits(state, geometry),
                .brain => registerBrainMenuHits(state, geometry),
                .text => registerTextMenuHits(state, geometry),
                .live_settings => registerLiveSettingsHits(state, geometry),
                .scope => registerScopeMenuHits(state, geometry),
                .more => registerMoreMenuHits(state, geometry),
                .create, .edit => {},
            }
        },
    }
}

/// Crew header toggle, one hit per open line, and the done fold's "Clear
/// done" button (registered after its row so it wins).
fn registerCrewHits(state: *runtime.AppState, geometry: Geometry) void {
    const companion = &state.companion_controller;
    const section = geometry.crew;
    if (section.w <= 0.0 or section.h <= 0.0) return;
    companion.addHit(crewHeaderRect(section), .crew_toggle);
    const lines = crewLinesNow(state);
    for (lines.lines[0..lines.count], 0..) |line, index| {
        const rect = crewLineRect(section, index);
        if (!crewLineFits(section, rect)) break;
        switch (line.kind) {
            .row => companion.addIndexedHit(rect, .crew_open, line.row),
            .done_fold => {
                companion.addHit(rect, .crew_done_toggle);
                companion.addHit(crewClearButton(rect), .crew_clear_done);
            },
            .show_all => companion.addHit(rect, .crew_show_all),
        }
    }
}

// ---- dock -------------------------------------------------------------------

const DockStatus = struct { text: []const u8, tone: enum { quiet, busy, attention, failure, live } };

fn dockStatus(state: *runtime.AppState) DockStatus {
    const companion = &state.companion_controller;
    const live = state.live_voice.presentation();
    if (live.active()) return .{ .text = live.label(), .tone = .live };
    const needs_you = dockNeedsYouCount(state);
    if (needs_you > 0) return .{ .text = if (needs_you == 1) "1 thing needs you" else framePrint(state, "{d} things need you", .{needs_you}), .tone = .attention };
    if (companion.presentation.has_failure) return .{ .text = "Needs a look", .tone = .failure };
    if (companion.recap_available) return .{ .text = "Welcome back · catch up?", .tone = .busy };
    const running = companion.crewRunningCount();
    if (companion.presentation.working and running > 0) return .{ .text = framePrint(state, "Working · {d} in crew", .{running}), .tone = .busy };
    if (companion.presentation.working) return .{ .text = "Working…", .tone = .busy };
    if (running > 0) return .{ .text = if (running == 1) "1 chat running" else framePrint(state, "{d} chats running", .{running}), .tone = .busy };
    return .{ .text = "Ready when you are", .tone = .quiet };
}

// Collapsed dock: a round character bubble with a badge; a one-line
// notification rides beside it only when something needs the user.
fn renderDock(state: *runtime.AppState, geometry: Geometry) void {
    const s = companionScale();
    const chrome = theme.companionChrome();
    const dock = geometry.dock;
    const bubble = geometry.dock_bubble;
    if (bubble.w < 24.0 * s or bubble.h < 24.0 * s) return;
    const radius = dock.h * 0.5;
    const dragging = if (state.companion_controller.dock_press) |press| press.dragged else false;
    queueRoundedRectClipped(state, offsetRect(dock, 0.0, @as(f32, if (dragging) 8.0 else 4.0) * s), color(theme.scrim(@as(f32, if (dragging) 0.3 else 0.2))), radius, geometry.window);
    const status = dockStatus(state);
    const status_color = switch (status.tone) {
        .quiet => chrome.text_subtle,
        .busy => chrome.identity_fg,
        .live => chrome.accent,
        .attention => chrome.warning,
        .failure => chrome.danger,
    };
    const ring = switch (status.tone) {
        .attention, .failure, .live => status_color,
        else => chrome.border,
    };
    queuePanel(state, dock, color(surface()), color(ring), radius, 1.0 * s);

    const appearance = activeAppearance(state);
    drawAvatar(state, avatarInSlot(geometry.dock_avatar, appearance.look), characterVisual(state), appearance);

    if (geometry.dock_text.w > 0.0) {
        const font = DOCK_TEXT_FONT * s;
        const line_h = font * 1.4;
        const text_rect: palette.Rect = .{ .x = geometry.dock_text.x, .y = dock.y + (dock.h - line_h) * 0.5, .w = geometry.dock_text.w, .h = line_h };
        queueBoldText(state, text_rect, truncatedText(state, .ui_bold, font, geometry.dock_text.w, status.text), color(status_color), font, dock);
    }

    // Badge on the bubble's top-right: a count when things need the user,
    // a dot while work runs or a recap is waiting.
    const count = dockNeedsYouCount(state);
    if (count > 0) {
        const label = if (count > 9) "9+" else framePrint(state, "{d}", .{count});
        const badge_font = 9.5 * s;
        const badge_h = 16.0 * s;
        const badge_w = @max(badge_h, text_measure.textWidth(.ui_bold, badge_font, label) + 8.0 * s);
        const badge: palette.Rect = .{ .x = bubble.x + bubble.w - badge_w + 3.0 * s, .y = bubble.y - 3.0 * s, .w = badge_w, .h = badge_h };
        queuePanel(state, badge, color(chrome.warning), color(surface()), badge_h * 0.5, 1.0 * s);
        const label_w = text_measure.textWidth(.ui_bold, badge_font, label);
        queueBoldText(state, .{ .x = badge.x + (badge.w - label_w) * 0.5, .y = badge.y + (badge_h - badge_font * 1.3) * 0.5, .w = label_w + 1.0, .h = badge_font * 1.3 }, label, color(surface()), badge_font, geometry.window);
    } else if (status.tone == .busy or status.tone == .failure) {
        const dot_size = 10.0 * s;
        const dot: palette.Rect = .{ .x = bubble.x + bubble.w - dot_size + 1.0 * s, .y = bubble.y - 1.0 * s, .w = dot_size, .h = dot_size };
        queuePanel(state, dot, color(status_color), color(surface()), dot_size * 0.5, 1.0 * s);
    }
}

/// Hover hint for the collapsed bubble (it carries no text when quiet).
fn renderDockTooltip(state: *runtime.AppState, geometry: Geometry) void {
    const companion = &state.companion_controller;
    if (companion.dock_press != null or companion.visibility != .collapsed_chip) return;
    const x = state.transcript_controller.palette_mouse_x;
    const y = state.transcript_controller.palette_mouse_y;
    if (!pointInRect(geometry.dock, x, y)) return;
    const label = framePrint(state, "Open {s} · drag to move", .{companion.identity.name.slice()});
    // renderTooltip flips above the bubble when it sits near the bottom edge.
    renderTooltip(state, geometry.window, geometry.dock, label);
}

fn dockNeedsYouCount(state: *runtime.AppState) usize {
    return needs_view.humanCount(state, null);
}

// ---- sidebar entry --------------------------------------------------------------

/// One COMPANIONS row in the sidebar (R2.2).
pub const SidebarCompanion = struct {
    name: []const u8,
    id: []const u8,
    host_id: []const u8,
    host_label: []const u8,
    is_remote: bool,
    host_online: bool,
    appearance: companion_roster.Appearance,
    lead: bool,
    needs_you: usize,
    /// Workspaces it has crew in (0 = idle).
    workspaces: usize,
    active: bool,
};

pub fn sidebarCompanionCount(state: *const runtime.AppState) usize {
    return state.companion_roster.count;
}

pub fn sidebarCompanion(state: *runtime.AppState, index: usize) SidebarCompanion {
    const roster = &state.companion_roster;
    const entry = &roster.entries[@min(index, companion_roster.MAX_UNIFIED_COMPANIONS - 1)];
    const active = index == roster.active_index;
    return .{
        .name = entry.name.slice(),
        .id = entry.id.slice(),
        .host_id = entry.hostIdSlice(),
        .host_label = entry.hostLabelSlice(),
        .is_remote = entry.is_remote,
        .host_online = entry.host_online,
        .appearance = entry.appearance(),
        .lead = entry.lead,
        .needs_you = needs_view.ownerCount(state, companionOwner(entry)),
        .workspaces = if (entry.is_remote) 0 else @max(if (active) crewWorkspaceCount(&state.companion_controller) else 0, indexWorkspaceCount(&state.companion_controller, entry.id.slice())),
        .active = active,
    };
}

/// Distinct workspaces among a companion's rows in the crew index.
fn indexWorkspaceCount(companion: *const controller, companion_id: []const u8) usize {
    var count: usize = 0;
    const rows = companion.crew_index[0..companion.crew_index_count];
    for (rows, 0..) |*row, index| {
        if (!std.mem.eql(u8, row.companion_id.slice(), companion_id)) continue;
        const seen = for (rows[0..index]) |*earlier| {
            if (std.mem.eql(u8, earlier.companion_id.slice(), companion_id) and std.mem.eql(u8, earlier.workspace_id.slice(), row.workspace_id.slice())) break true;
        } else false;
        if (!seen) count += 1;
    }
    return count;
}

/// Distinct workspaces among the active companion's crew rows.
fn crewWorkspaceCount(companion: *const controller) usize {
    var count: usize = 0;
    for (companion.crew[0..companion.crew_count], 0..) |*row, index| {
        const seen = for (companion.crew[0..index]) |*earlier| {
            if (std.mem.eql(u8, earlier.workspace_id.slice(), row.workspace_id.slice())) break true;
        } else false;
        if (!seen) count += 1;
    }
    return count;
}

/// The "Needs you" total of the sidebar row and the header button: the union
/// `needs_you_view.humanCount` keeps.
pub fn sidebarNeedsYouTotal(state: *runtime.AppState) usize {
    return needs_view.humanCount(state, null);
}

/// Avatar ring state for the active companion or any sidebar companion.
pub const CrewRingState = controller.CrewRingState;

pub fn activeCrewRingState(state: *const runtime.AppState) CrewRingState {
    return state.companion_controller.crewRingState();
}

pub fn sidebarCrewRingState(state: *const runtime.AppState, index: usize) CrewRingState {
    if (index >= state.companion_roster.count) return .none;
    if (index == state.companion_roster.active_index) return state.companion_controller.crewRingState();
    return state.companion_controller.crewRingStateForIndex(state.companion_roster.entries[index].id.slice());
}

/// Draws a subtle crisp-chrome status ring around a companion avatar when any
/// crew is working (breathing accent pulse; static under reduced motion) or
/// needs user attention (warning orange).
fn drawCrewAvatarRing(
    state: *runtime.AppState,
    slot: palette.Rect,
    ring_state: CrewRingState,
    stroke_css: f32,
    pad_css: f32,
    clip: ?palette.Rect,
) void {
    if (ring_state == .none or slot.w <= 0.0 or slot.h <= 0.0) return;
    const s = companionScale();
    const ring_rgba: [4]f32 = switch (ring_state) {
        .none => return,
        .needs_you => theme.warning(),
        .working => blk: {
            if (state.app_config.reduced_motion.companion) {
                break :blk theme.withAlpha(theme.accent(), 200);
            }
            state.sidebar_pulse_animating = true;
            const pulse = theme.activityPulse(profiler.nowNs());
            const alpha: u8 = @intFromFloat(115.0 + pulse * 140.0);
            break :blk theme.withAlpha(theme.accent(), alpha);
        },
    };
    const stroke = snappedStroke(stroke_css * s);
    const pad = pad_css * s;
    const side = @max(slot.w, slot.h) + pad * 2.0;
    const cx = slot.x + slot.w * 0.5;
    const cy = slot.y + slot.h * 0.5;
    const ring_rect = snappedRect(.{ .x = cx - side * 0.5, .y = cy - side * 0.5, .w = side, .h = side });
    if (ring_rect.w <= 0.0 or ring_rect.h <= 0.0) return;
    const radius = @min(ring_rect.w, ring_rect.h) * 0.5;
    const stroke_col = color(ring_rgba);
    // Transparent center with matching RGB so the SDF shader composites edges without white halo.
    const fill_col: palette.Color = .{ .r = stroke_col.r, .g = stroke_col.g, .b = stroke_col.b, .a = 0.0 };
    if (clip) |c| {
        const snapped_clip = snappedRect(nonNegativeRect(c));
        if (snapped_clip.w <= 0.0 or snapped_clip.h <= 0.0) return;
        state.palette_overlay_batch.panelClipped(state.allocator, ring_rect, fill_col, stroke_col, radius, stroke, snapped_clip) catch |err| log.warn("failed to queue avatar ring: {s}", .{@errorName(err)});
    } else {
        state.palette_overlay_batch.panel(state.allocator, ring_rect, fill_col, stroke_col, radius, stroke) catch |err| log.warn("failed to queue avatar ring: {s}", .{@errorName(err)});
    }
}

/// Draws the companion crew ring around a sidebar companion avatar row.
pub fn drawSidebarAvatarRing(state: *runtime.AppState, index: usize, rect: palette.Rect, clip: palette.Rect) void {
    drawCrewAvatarRing(state, rect, sidebarCrewRingState(state, index), 1.5, 2.0, clip);
}

/// A companion's sidebar avatar: the active one shows its live state.
pub fn drawSidebarAvatarAt(state: *runtime.AppState, index: usize, rect: palette.Rect, clip: palette.Rect) void {
    const row = sidebarCompanion(state, index);
    const visual: controller.VisualState = if (row.active) state.companion_controller.visualState() else indexVisual(state, index, row.needs_you);
    drawAvatarWith(state, avatarInSlot(rect, row.appearance.look), visual, row.appearance, .{ .clip = clip, .badge = false });
}

/// A non-active companion's pose from the crew index and its needs-you
/// count: waiting when something needs the user, blocked on a failed crew
/// chat, working while crew runs, else idle.
fn indexVisual(state: *runtime.AppState, index: usize, needs_you: usize) controller.VisualState {
    const companion = &state.companion_controller;
    const id = state.companion_roster.entries[index].id.slice();
    var running = false;
    var failed = false;
    var waiting = needs_you > 0;
    for (companion.crew_index[0..companion.crew_index_count]) |*row| {
        if (!std.mem.eql(u8, row.companion_id.slice(), id)) continue;
        switch (row.attention) {
            .running => running = true,
            .failed => failed = true,
            .approval => waiting = true,
            .blocked, .done, .idle => {},
        }
    }
    const pose: controller.Pose = if (waiting) .approval else if (failed) .paused else if (running) .working else .idle;
    return .{ .pose = pose, .show_approval = waiting, .show_failure = failed };
}

/// Placeholder avatar (Cubby) for the sidebar before any companion exists.
pub fn drawSidebarAvatar(state: *runtime.AppState, rect: palette.Rect, clip: palette.Rect) void {
    const appearance = activeAppearance(state);
    drawAvatarWith(state, avatarInSlot(rect, appearance.look), .{ .pose = .idle, .show_approval = false, .show_failure = false }, appearance, .{ .thumbnail = true, .clip = clip });
}

/// Opens the panel; with no companion yet `reconcileSheets` adds the create sheet.
pub fn openFromSidebar(state: *runtime.AppState) void {
    if (!state.isCompanionEnabled()) return;
    state.openCompanion();
    state.markDirty();
}

/// Sidebar COMPANIONS row: that companion in the main (full) view.
pub fn openFullView(state: *runtime.AppState, index: ?usize, tab: ?controller.FullTab) void {
    if (!state.isCompanionEnabled()) return;
    if (tab) |value| state.companion_controller.full_tab = value;
    const target_index = index orelse state.companion_roster.active_index;
    if (target_index < state.companion_roster.count and state.companion_roster.entries[target_index].is_remote) {
        state.openRemoteCompanionView(target_index);
        if (tab) |value| state.companion_controller.full_tab = value;
        return;
    }
    // The main view: the companion's thread in a normal chat pane.
    if (state.openCompanionMainView(target_index)) {
        if (tab != null) {
            state.companion_controller.inspector_page = .companion;
            state.setSidePanelOpen(true);
        }
        return;
    }
    // Thread not in the projection yet: the expanded panel stands in.
    if (index) |value| if (value != state.companion_roster.active_index) state.selectCompanion(value);
    state.openCompanion();
    state.companion_controller.expanded = true;
    if (tab) |value| state.companion_controller.full_tab = value;
    state.markDirty();
}

/// The companion that started a chat (its crew), for "started by" chips.
pub const CrewOwner = struct { index: usize, name: []const u8, appearance: companion_roster.Appearance };

/// Uses the active companion's crew rows (daemon chat links); other
/// companions' crew arrives with `companion.crew.list` (R2.1).
pub fn crewOwnerFor(state: *runtime.AppState, workspace_id: []const u8, thread_id: []const u8) ?CrewOwner {
    if (!state.isCompanionEnabled()) return null;
    const companion = &state.companion_controller;
    // Every companion's crew, from the daemon's crew index.
    for (companion.crew_index[0..companion.crew_index_count]) |*row| {
        if (!std.mem.eql(u8, row.workspace_id.slice(), workspace_id) or !std.mem.eql(u8, row.thread_id.slice(), thread_id)) continue;
        const index = state.companion_roster.indexForId(row.companion_id.slice()) orelse continue;
        const entry = &state.companion_roster.entries[index];
        return .{ .index = index, .name = entry.name.slice(), .appearance = entry.appearance() };
    }
    const active = state.companion_roster.activeConst() orelse return null;
    for (companion.crew[0..companion.crew_count]) |*row| {
        if (std.mem.eql(u8, row.workspace_id.slice(), workspace_id) and std.mem.eql(u8, row.thread_id.slice(), thread_id)) {
            return .{ .index = state.companion_roster.active_index, .name = active.name.slice(), .appearance = active.appearance() };
        }
    }
    return null;
}

/// "Companions here" (R2.2 §5) for one workspace: who has crew in it, and
/// who is limited to other workspaces.
pub const HereEntry = struct { index: usize, name: []const u8, appearance: companion_roster.Appearance, chats: usize, blocked: bool, limited_to: []const u8 = "" };
pub const MAX_HERE: usize = 4;
pub const Here = struct { entries: [MAX_HERE]HereEntry = undefined, count: usize = 0 };

pub fn companionsHere(state: *runtime.AppState, workspace_id: []const u8) Here {
    var here: Here = .{};
    if (!state.isCompanionEnabled() or std.mem.eql(u8, workspace_id, companion_roster.HOME_WORKSPACE_ID)) return here;
    const roster = &state.companion_roster;
    const companion = &state.companion_controller;
    for (roster.items(), 0..) |*entry, index| {
        if (here.count == MAX_HERE) break;
        var chats: usize = 0;
        if (index == roster.active_index) {
            for (companion.crew[0..companion.crew_count]) |*row| {
                if (std.mem.eql(u8, row.workspace_id.slice(), workspace_id)) chats += 1;
            }
        }
        var indexed: usize = 0;
        for (companion.crew_index[0..companion.crew_index_count]) |*row| {
            if (std.mem.eql(u8, row.companion_id.slice(), entry.id.slice()) and std.mem.eql(u8, row.workspace_id.slice(), workspace_id)) indexed += 1;
        }
        chats = @max(chats, indexed);
        const blocked = entry.scope == .selected and !entry.scopeIncludes(workspace_id);
        if (chats == 0 and !blocked) continue;
        here.entries[here.count] = .{ .index = index, .name = entry.name.slice(), .appearance = entry.appearance(), .chats = chats, .blocked = blocked, .limited_to = if (blocked) scopeLabels(state, entry) else "" };
        here.count += 1;
    }
    return here;
}

/// "verde-website, notes": the workspaces a selected-scope companion may use.
fn scopeLabels(state: *runtime.AppState, entry: *const companion_roster.Companion) []const u8 {
    var out: std.ArrayList(u8) = .empty;
    const arena = state.palette_frame_text_arena.allocator();
    for (entry.scopeWorkspaceIds(), 0..) |*id, index| {
        if (index > 0) out.appendSlice(arena, ", ") catch return "";
        var label: []const u8 = id.slice();
        for (state.project_controller.projects.items) |*project| {
            if (std.mem.eql(u8, project.id, id.slice())) label = project.label;
        }
        out.appendSlice(arena, label) catch return "";
    }
    return out.items;
}

/// A small still avatar for chips and strips.
pub fn drawChipAvatar(state: *runtime.AppState, appearance: companion_roster.Appearance, rect: palette.Rect, clip: palette.Rect) void {
    drawAvatarWith(state, avatarInSlot(rect, appearance.look), .{ .pose = .idle, .show_approval = false, .show_failure = false }, appearance, .{ .thumbnail = true, .clip = clip });
}

/// Palette "New companion…": the panel straight into the create sheet.
pub fn openNewCompanion(state: *runtime.AppState) void {
    if (!state.isCompanionEnabled()) return;
    state.openCompanion();
    openCreateSheet(state);
}

// ---- panel ------------------------------------------------------------------

fn renderPanel(state: *runtime.AppState, geometry: Geometry) void {
    if (geometry.panel.w <= 0.0 or geometry.panel.h <= 0.0) return;
    const s = companionScale();
    const chrome = theme.companionChrome();
    if (state.companion_controller.menu.isSheet()) {
        // The sheet replaces the panel's contents (composer included).
        if (!state.companion_controller.expanded and !geometry.docked and !theme.isLightPalette()) queueRect(state, geometry.window, color(theme.scrim(0.18)));
        return sheetPass(state, geometry, .draw);
    }
    if (state.companion_controller.expanded or geometry.docked) {
        // Flush with the workspace like a maximized pane or the right side
        // panel: square, no shadow, only a hairline against the panes.
        queueRect(state, geometry.panel, color(surface()));
        queueRect(state, .{ .x = geometry.panel.x, .y = geometry.panel.y, .w = snappedStroke(1.0 * s), .h = geometry.panel.h }, color(chrome.menu_border));
    } else {
        // Light palettes skip the window dim and use a far lighter shadow:
        // black at dark-theme strength read as a heavy grey slab there.
        const light = theme.isLightPalette();
        if (!light) queueRect(state, geometry.window, color(theme.scrim(0.18)));
        // Soft drop shadow without a blur primitive: low-alpha rounded rects
        // that grow outward, so the edge fades instead of ending in a slab.
        const shadow_alpha: f32 = if (light) 0.025 else 0.08;
        for ([_]f32{ 14.0, 9.0, 4.0 }) |spread| {
            queueRoundedRectClipped(state, expandedOffsetRect(geometry.panel, spread * s, spread * 0.4 * s), color(theme.scrim(shadow_alpha)), (14.0 + spread) * s, geometry.window);
        }
        // Neutral edge: themes whose border role is accent-tinted would
        // otherwise outline the panel in accent, and only the focused
        // composer should carry accent.
        queuePanel(state, geometry.panel, color(surface()), color(chrome.menu_border), 14.0 * s, 1.0 * s);
    }
    renderHeader(state, geometry);
    if (state.companion_controller.view == .schedules) {
        renderSchedules(state, geometry);
    } else {
        renderConversation(state, geometry);
        renderInbox(state, geometry);
        renderCrew(state, geometry);
    }
    if (geometry.right_panel.w > 0.0) renderRightPanel(state, geometry);
    renderErrorStrip(state, geometry);
    renderRecap(state, geometry);
    renderApproval(state, geometry);
    renderCrewStrip(state, geometry);
    renderFooter(state, geometry);
    renderCrewStripPopover(state, geometry);
    renderMainFocusRing(state);
    renderLivePill(state, geometry);
    switch (state.companion_controller.menu) {
        .none => {},
        .companions => renderCompanionMenu(state, geometry),
        .brain => renderBrainMenu(state, geometry),
        .text => renderTextMenu(state, geometry),
        .live_settings => renderLiveSettings(state, geometry),
        .scope => renderScopeMenu(state, geometry),
        .more => renderMoreMenu(state, geometry),
        .create, .edit => {},
    }
    if (state.companion_controller.menu == .none) {
        renderLivePillTooltip(state, geometry);
        renderHeaderTooltip(state, geometry);
        renderScheduleTooltip(state, geometry);
        renderCrewTooltip(state, geometry);
    }
}

/// What each header control does, shown on hover (the glyphs alone are terse).
fn headerTooltipAt(state: *runtime.AppState, geometry: Geometry, x: f32, y: f32) ?struct { target: palette.Rect, label: []const u8 } {
    const companion = &state.companion_controller;
    const name = companion.identity.name.slice();
    if (pointInRect(geometry.new_button, x, y)) return .{ .target = geometry.new_button, .label = framePrint(state, "New conversation with {s}", .{name}) };
    if (pointInRect(geometry.close_button, x, y)) return .{ .target = geometry.close_button, .label = "Minimize" };
    if (pointInRect(geometry.expand_button, x, y))
        return .{ .target = geometry.expand_button, .label = if (companion.expanded) "Back to the side panel" else "Open full view" };
    if (pointInRect(geometry.live_button, x, y))
        return .{ .target = geometry.live_button, .label = if (state.live_voice.engine != null) "End Live voice · Ctrl+Alt+Space" else "Talk live with your companion · Ctrl+Alt+Space" };
    if (pointInRect(geometry.search_button, x, y))
        return .{ .target = geometry.search_button, .label = "Find in chat" };
    if (pointInRect(geometry.schedules_button, x, y))
        return .{ .target = geometry.schedules_button, .label = if (companion.view == .schedules) "Back to conversation" else "Scheduled tasks" };
    if (companion.identity.count > 1) {
        if (pointInRect(geometry.prev_button, x, y)) return .{ .target = geometry.prev_button, .label = "Previous companion" };
        if (pointInRect(geometry.next_button, x, y)) return .{ .target = geometry.next_button, .label = "Next companion" };
    }
    if (pointInRect(geometry.name_button, x, y) or pointInRect(geometry.avatar, x, y))
        return .{ .target = geometry.name_button, .label = framePrint(state, "Switch companion, edit {s}, rename, standing orders", .{name}) };
    return null;
}

/// Brain chip text for a "Provider · model · reasoning" label: the model's
/// short readable name with its reasoning level ("Wonder Full 1.0 · Low"),
/// else the model alone (the caller ellipsizes it if even that is too
/// wide). The provider only shows when there is no model segment; the
/// tooltip carries the full label. Never cuts a word.
fn brainChipLabel(label: []const u8, font: f32, max_w: f32) []const u8 {
    const separator = " \u{00B7} ";
    var parts: [3][]const u8 = .{ "", "", "" };
    var count: usize = 0;
    var rest = label;
    while (count < parts.len) {
        const cut = std.mem.indexOf(u8, rest, separator) orelse {
            parts[count] = rest;
            count += 1;
            break;
        };
        parts[count] = rest[0..cut];
        count += 1;
        rest = rest[cut + separator.len ..];
    }
    if (count < 2) return label;
    const model = prettyModelName(&brain_model_buf, stripProviderPrefix(parts[1], parts[0]));
    const full = if (count >= 3)
        std.fmt.bufPrint(&brain_label_buf, "{s}{s}{s}", .{ model, separator, parts[2] }) catch model
    else
        std.fmt.bufPrint(&brain_label_buf, "{s}", .{model}) catch model;
    if (text_measure.textWidth(.ui, font, full) <= max_w) return full;
    // The full label does not fit: show the model's short name alone
    // ("Default (Wonder 1.0) · Low" → "Wonder 1.0"); the tooltip has the rest.
    const short = if (std.mem.startsWith(u8, model, "Default (") and std.mem.endsWith(u8, model, ")")) model["Default (".len .. model.len - 1] else model;
    return std.fmt.bufPrint(&brain_label_buf, "{s}", .{short}) catch short;
}

/// The brain label with an unset model resolved the way the main composer
/// resolves it: "Muse" or "Muse · default" becomes
/// "Muse · Default (Wonder 1.0)" (the remembered model for that provider,
/// else its built-in default). Unchanged when a model is set or none can be
/// resolved.
fn brainLabel(state: *runtime.AppState) []const u8 {
    const label = state.companion_controller.identity.brain.slice();
    const separator = " \u{00B7} ";
    const provider_end = std.mem.indexOf(u8, label, separator) orelse label.len;
    const after_provider = if (provider_end < label.len) label[provider_end + separator.len ..] else "";
    const model_end = std.mem.indexOf(u8, after_provider, separator) orelse after_provider.len;
    const model = after_provider[0..model_end];
    if (model.len > 0 and !std.ascii.eqlIgnoreCase(model, "default")) return label;
    const provider = companionProvider(state) orelse return label;
    var default_buf: [96]u8 = undefined;
    const default_label = resolvedDefaultModelLabel(state, provider, label[0..provider_end], &default_buf) orelse return label;
    const rest = after_provider[model_end..];
    return std.fmt.bufPrint(&brain_resolved_buf, "{s}{s}{s}{s}", .{ label[0..provider_end], separator, default_label, rest }) catch label;
}

var brain_resolved_buf: [192]u8 = undefined;

/// The Companion's model name as its header chip spells it, at full width
/// ("Default (Wonder Full 1.0) · Low", or "Opus 4.1 · High"), copied into
/// `buf`. The composer footer uses this so header and footer read the same.
pub fn modelLabel(state: *runtime.AppState, buf: []u8) []const u8 {
    const text = brainChipLabel(brainLabel(state), 1.0, std.math.floatMax(f32));
    var n = @min(text.len, buf.len);
    // Never cut inside a multi-byte codepoint (the " · " separator).
    while (n > 0 and n < text.len and (text[n] & 0xC0) == 0x80) n -= 1;
    @memcpy(buf[0..n], text[0..n]);
    return buf[0..n];
}

/// Provider of the active companion: its thread's, else the roster entry's.
fn companionProvider(state: *runtime.AppState) ?runtime.Provider {
    if (state.activeCompanionThread()) |thread| return thread.provider;
    const companion = state.companion_roster.activeConst() orelse return null;
    return std.meta.stringToEnum(runtime.Provider, companion.provider.slice());
}

/// "Default (<short model name>)" for `provider`, or null when no concrete
/// model can be named (the provider's own "default" alias with no label).
fn resolvedDefaultModelLabel(state: *runtime.AppState, provider: runtime.Provider, provider_name: []const u8, buf: []u8) ?[]const u8 {
    // Codex's default is whatever this host's live model/list marked default (or listed first).
    var ref: []const u8 = if (provider == .codex) state.cachedDefaultModelRefForProvider(.codex) else builtinDefaultModel(provider) orelse return null;
    if (std.meta.stringToEnum(app_config.ChatProvider, @tagName(provider))) |config_provider| {
        if (state.app_config.remembered_models[@backingInt(config_provider)]) |entry| {
            if (entry.model.len > 0) ref = entry.model;
        }
    }
    const label = staticModelLabel(provider, ref) orelse ref;
    if (std.mem.startsWith(u8, label, "Default (")) return label;
    if (std.ascii.eqlIgnoreCase(label, "default")) return null;
    var pretty_buf: [96]u8 = undefined;
    const short = prettyModelName(&pretty_buf, stripProviderPrefix(label, provider_name));
    return std.fmt.bufPrint(buf, "Default ({s})", .{short}) catch null;
}

fn builtinDefaultModel(provider: runtime.Provider) ?[]const u8 {
    return switch (provider) {
        .codex => provider_models.DEFAULT_CODEX_MODEL,
        .opencode => provider_models.DEFAULT_OPENCODE_MODEL,
        .claude => provider_models.DEFAULT_CLAUDE_MODEL,
        .cursor => provider_models.DEFAULT_CURSOR_MODEL,
        .pi => provider_models.DEFAULT_PI_MODEL,
        .fx => provider_models.DEFAULT_FX_MODEL,
        .antigravity => provider_models.DEFAULT_ANTIGRAVITY_MODEL,
        .grok => provider_models.DEFAULT_GROK_MODEL,
        .muse => provider_models.DEFAULT_MUSE_MODEL,
        .custom_acp => null,
    };
}

/// Label of `ref` in the provider's built-in model table, if listed.
fn staticModelLabel(provider: runtime.Provider, ref: []const u8) ?[]const u8 {
    const options: []const provider_models.ModelOption = switch (provider) {
        .codex => &provider_models.CODEX_MODEL_OPTIONS,
        .opencode => &provider_models.OPENCODE_MODEL_OPTIONS,
        .claude => &provider_models.CLAUDE_MODEL_OPTIONS,
        .cursor => &provider_models.CURSOR_MODEL_OPTIONS,
        .pi => &provider_models.PI_MODEL_OPTIONS,
        .fx => &provider_models.FX_MODEL_OPTIONS,
        .antigravity => &provider_models.ANTIGRAVITY_MODEL_OPTIONS,
        .grok => &provider_models.GROK_MODEL_OPTIONS,
        .muse => &provider_models.MUSE_MODEL_OPTIONS,
        .custom_acp => return null,
    };
    for (options) |option| {
        const value = option.value orelse continue;
        if (std.mem.eql(u8, value, ref)) return option.label;
    }
    return null;
}

test "unset companion model resolves to the provider default's short name" {
    var buf: [96]u8 = undefined;
    try std.testing.expectEqualStrings("Wonder 1.0", prettyModelName(&buf, stripProviderPrefix(staticModelLabel(.muse, provider_models.DEFAULT_MUSE_MODEL).?, "Muse")));
    try std.testing.expect(std.mem.startsWith(u8, staticModelLabel(.claude, provider_models.DEFAULT_CLAUDE_MODEL).?, "Default ("));
}

/// "muse-wonder-full-1.0" under provider "Muse" → "wonder-full-1.0": the
/// provider already appears in the tooltip, so the chip leads with the model.
fn stripProviderPrefix(model: []const u8, provider: []const u8) []const u8 {
    if (provider.len == 0 or model.len <= provider.len + 1) return model;
    if (!std.ascii.eqlIgnoreCase(model[0..provider.len], provider)) return model;
    const next = model[provider.len];
    if (next != '-' and next != '_' and next != ' ') return model;
    return model[provider.len + 1 ..];
}

var brain_model_buf: [96]u8 = undefined;
var brain_label_buf: [128]u8 = undefined;

/// "muse-wonder-full-1.0" → "Muse Wonder Full 1.0"; names that already read
/// as words (with spaces or capitals) are kept as they are.
fn prettyModelName(buf: []u8, raw: []const u8) []const u8 {
    if (raw.len == 0 or raw.len > buf.len) return raw;
    if (std.mem.indexOfScalar(u8, raw, ' ') != null) return raw;
    for (raw) |c| if (std.ascii.isUpper(c)) return raw;
    if (std.mem.indexOfAny(u8, raw, "-_") == null) return raw;
    var start_of_word = true;
    for (raw, 0..) |c, i| {
        if (c == '-' or c == '_') {
            buf[i] = ' ';
            start_of_word = true;
        } else {
            buf[i] = if (start_of_word) std.ascii.toUpper(c) else c;
            start_of_word = false;
        }
    }
    return buf[0..raw.len];
}

test "companion brain chip prefers the model's readable name" {
    const full = "Muse \u{00B7} muse-wonder-full-1.0 \u{00B7} Low";
    try std.testing.expectEqualStrings("Wonder Full 1.0 \u{00B7} Low", brainChipLabel(full, 12.0, 10_000.0));
    // Short on space: reasoning goes first, the model name stays.
    try std.testing.expectEqualStrings("Wonder Full 1.0", brainChipLabel(full, 12.0, 1.0));
    try std.testing.expectEqualStrings("Opus 4.1", brainChipLabel("Claude \u{00B7} Opus 4.1", 12.0, 10_000.0));
    try std.testing.expectEqualStrings("New-chat default", brainChipLabel("New-chat default", 12.0, 10_000.0));
    // Too narrow for the full resolved label: the short model name alone.
    try std.testing.expectEqualStrings("Wonder 1.0", brainChipLabel("Muse \u{00B7} Default (Wonder 1.0) \u{00B7} Low", 12.0, 1.0));
}

fn renderHeaderTooltip(state: *runtime.AppState, geometry: Geometry) void {
    const tip = headerTooltipAt(state, geometry, state.transcript_controller.palette_mouse_x, state.transcript_controller.palette_mouse_y) orelse return;
    renderTooltip(state, geometry.window, tip.target, tip.label);
}

/// A small label just below `target`, kept inside the window.
fn renderTooltip(state: *runtime.AppState, window: palette.Rect, target: palette.Rect, label: []const u8) void {
    const s = companionScale();
    const chrome = theme.companionChrome();
    const font = META_FONT * s;
    const pad_x = 8.0 * s;
    const text_w = text_measure.textWidth(.ui, font, label);
    const w = text_w + pad_x * 2.0;
    const h = 24.0 * s;
    var rect: palette.Rect = .{ .x = target.x + (target.w - w) * 0.5, .y = target.y + target.h + 6.0 * s, .w = w, .h = h };
    rect.x = std.math.clamp(rect.x, window.x + 4.0 * s, @max(window.x + window.w - w - 4.0 * s, window.x));
    if (rect.y + h > window.y + window.h) rect.y = target.y - h - 6.0 * s;
    queuePanel(state, rect, color(chrome.surface_deep), color(chrome.border), 6.0 * s, 1.0 * s);
    queueText(state, .{ .x = rect.x + pad_x, .y = rect.y + (h - font * 1.3) * 0.5, .w = text_w + 1.0, .h = font * 1.3 }, label, color(chrome.text), font, rect);
}

// Header: who the companion is, its brain, the roster switcher, and controls.
fn renderHeader(state: *runtime.AppState, geometry: Geometry) void {
    const s = companionScale();
    const chrome = theme.companionChrome();
    const header = geometry.header;
    if (header.w < 160.0 * s or header.h < 40.0 * s) return;
    const identity = &state.companion_controller.identity;
    const appearance = activeAppearance(state);
    drawCrewAvatarRing(state, geometry.avatar, activeCrewRingState(state), if (geometry.full) 2.0 else 1.5, 2.0, geometry.header);
    drawAvatar(state, avatarInSlot(geometry.avatar, appearance.look), characterVisual(state), appearance);

    if (geometry.full) return renderFullHeader(state, geometry);
    const name_rect = geometry.name_button;
    const name_w = @max(name_rect.w - 26.0 * s, 0.0);
    queueBoldText(state, .{ .x = name_rect.x + 4.0 * s, .y = name_rect.y + 2.0 * s, .w = name_w, .h = 20.0 * s }, truncatedText(state, .ui_bold, 15.0 * s, name_w, identity.name.slice()), color(chrome.text), 15.0 * s, header);
    const caret_x = name_rect.x + 4.0 * s + @min(text_measure.textWidth(.ui_bold, 15.0 * s, identity.name.slice()), name_w) + 6.0 * s;
    queueChevronDown(state, .{ .x = caret_x, .y = name_rect.y + (name_rect.h - 13.0 * s) * 0.5, .w = 13.0 * s, .h = 13.0 * s }, color(chrome.text_muted), header);

    if (identity.count > 1) {
        renderHeaderButton(state, geometry.prev_button, "‹");
        renderHeaderButton(state, geometry.next_button, "›");
    }
    renderHeaderIconButton(state, geometry.new_button, NF_COD_ADD);
    renderSchedulesButton(state, geometry.schedules_button);
    renderHeaderIconButton(state, geometry.expand_button, if (state.companion_controller.expanded) NF_MD_ARROW_COLLAPSE else NF_MD_ARROW_EXPAND);
    renderLiveButton(state, geometry.live_button);
    renderHeaderIconButton(state, geometry.search_button, "\u{ea6d}");
    renderHeaderIconButton(state, geometry.close_button, NF_COD_CHROME_MINIMIZE);
    const header_stroke = theme.ui.hairlineWidth();
    queueRect(state, .{ .x = header.x, .y = @round(header.y + header.h) - header_stroke, .w = header.w, .h = header_stroke }, color(theme.ui.dividerColor()));
}

/// Codicon chevron-down from the icon font; the UI text face has no
/// legible small caret glyph.
const NF_COD_CHEVRON_DOWN = "\u{EAB4}";
const NF_COD_CHEVRON_RIGHT = "\u{EAB6}";
/// Icon-font glyphs so every header button draws from one family.
const NF_COD_ADD = "\u{EA60}";
const NF_COD_CHROME_MINIMIZE = "\u{EABA}";
/// Same expand / collapse glyphs as the workspace pane zoom control.
const NF_MD_ARROW_EXPAND = "\u{F0616}";
const NF_MD_ARROW_COLLAPSE = "\u{F0615}";

fn queueChevronDown(state: *runtime.AppState, rect: palette.Rect, fill: palette.Color, clip: palette.Rect) void {
    state.palette_overlay_batch.roleText(state.allocator, nonNegativeRect(rect), NF_COD_CHEVRON_DOWN, fill, rect.h, .icon, null, nonNegativeRect(clip)) catch |err| log.warn("failed to queue chevron: {s}", .{@errorName(err)});
}

fn queueIcon(state: *runtime.AppState, rect: palette.Rect, glyph: []const u8, fill: palette.Color, clip: palette.Rect) void {
    state.palette_overlay_batch.roleText(state.allocator, nonNegativeRect(rect), glyph, fill, rect.h, .icon, null, nonNegativeRect(clip)) catch |err| log.warn("failed to queue icon: {s}", .{@errorName(err)});
}

/// Badge text on the header clock: enabled schedules, or null when none.
fn scheduleBadgeLabel(state: *runtime.AppState) ?[]const u8 {
    const count = state.companion_controller.enabledScheduleCount();
    if (count == 0) return null;
    return if (count > 9) "9+" else framePrint(state, "{d}", .{count});
}

// Header clock: opens the scheduled-tasks view (accent ring while it is
// shown) and badges how many schedules are enabled.
fn renderSchedulesButton(state: *runtime.AppState, rect: palette.Rect) void {
    if (rect.w <= 0.0 or rect.h <= 0.0) return;
    const s = companionScale();
    const chrome = theme.companionChrome();
    const active = state.companion_controller.view == .schedules;
    const hovered = headerButtonHovered(state, rect);
    if (active) {
        queuePanel(state, rect, color(opaqueOver(surface(), chrome.menu_selected)), color(chrome.accent), 7.0 * s, 1.0 * s);
    } else {
        queuePanel(state, rect, color(headerButtonFill(hovered)), color(hairline()), 7.0 * s, 1.0 * s);
    }
    const icon = 15.0 * s;
    queueIcon(state, .{ .x = rect.x + (rect.w - icon) * 0.5, .y = rect.y + (rect.h - icon) * 0.5, .w = icon, .h = icon }, NF_COD_WATCH, color(if (active) chrome.accent else headerGlyphColor(hovered)), rect);
    const label = scheduleBadgeLabel(state) orelse return;
    const font = 9.0 * s;
    const badge_h = 14.0 * s;
    const label_w = text_measure.textWidth(.ui_bold, font, label);
    const badge_w = @max(badge_h, label_w + 7.0 * s);
    const badge: palette.Rect = .{ .x = rect.x + rect.w - badge_w + 4.0 * s, .y = rect.y - 4.0 * s, .w = badge_w, .h = badge_h };
    queuePanel(state, badge, color(chrome.accent), color(surface()), badge_h * 0.5, 1.0 * s);
    queueBoldText(state, .{ .x = badge.x + (badge.w - label_w) * 0.5, .y = badge.y + (badge_h - font * 1.3) * 0.5, .w = label_w + 1.0, .h = font * 1.3 }, label, color(chrome.accent_fg), font, badge);
}

/// Header button carrying an icon-font glyph (expand / collapse).
fn renderHeaderIconButton(state: *runtime.AppState, rect: palette.Rect, glyph: []const u8) void {
    if (rect.w <= 0.0 or rect.h <= 0.0) return;
    const s = companionScale();
    const hovered = headerButtonHovered(state, rect);
    queuePanel(state, rect, color(headerButtonFill(hovered)), color(hairline()), theme.ui.RADIUS_SM * s, theme.ui.hairlineWidth());
    const icon = 15.0 * s;
    queueIcon(state, .{ .x = rect.x + (rect.w - icon) * 0.5, .y = rect.y + (rect.h - icon) * 0.5, .w = icon, .h = icon }, glyph, color(headerGlyphColor(hovered)), rect);
}

/// Header buttons are 28px squares; the hover wash shows the whole target,
/// not just the 15px glyph.
fn headerButtonHovered(state: *runtime.AppState, rect: palette.Rect) bool {
    if (state.companion_controller.menu != .none) return false;
    return pointInRect(rect, state.transcript_controller.palette_mouse_x, state.transcript_controller.palette_mouse_y);
}

fn headerButtonFill(hovered: bool) [4]f32 {
    return if (hovered) theme.companionChrome().menu_hover else surface();
}

fn headerGlyphColor(hovered: bool) [4]f32 {
    const chrome = theme.companionChrome();
    return if (hovered) chrome.text else chrome.text_muted;
}

fn renderHeaderButton(state: *runtime.AppState, rect: palette.Rect, glyph: []const u8) void {
    if (rect.w <= 0.0 or rect.h <= 0.0) return;
    const s = companionScale();
    const hovered = headerButtonHovered(state, rect);
    queuePanel(state, rect, color(headerButtonFill(hovered)), color(hairline()), theme.ui.RADIUS_SM * s, theme.ui.hairlineWidth());
    queueCenteredText(state, rect, glyph, color(headerGlyphColor(hovered)), 14.0 * s, .ui_bold, rect);
}

fn attentionColor(chrome: theme.CompanionChrome, attention: controller.Attention) [4]f32 {
    return switch (attention) {
        .approval, .blocked => chrome.warning,
        .failed => chrome.danger,
        .running => chrome.accent,
        .done => chrome.identity_fg,
        .idle => chrome.text_subtle,
    };
}

fn renderSectionTitle(state: *runtime.AppState, section: palette.Rect, title: []const u8) void {
    const s = companionScale();
    const chrome = theme.companionChrome();
    queueBoldText(state, .{ .x = section.x + 2.0 * s, .y = section.y + 2.0 * s, .w = section.w, .h = 16.0 * s }, title, color(chrome.text_muted), 12.0 * s, section);
}

// Needs-you inbox: every chat on the machine waiting on the user.
fn renderInbox(state: *runtime.AppState, geometry: Geometry) void {
    const companion = &state.companion_controller;
    const shown = @min(companion.inbox_count, MAX_INBOX_ROWS_SHOWN);
    if (shown == 0 or geometry.inbox.h <= 0.0) return;
    const title = if (companion.inbox_count > shown)
        framePrint(state, "NEEDS YOU · {d} (showing {d})", .{ companion.inbox_count, shown })
    else
        framePrint(state, "NEEDS YOU · {d}", .{companion.inbox_count});
    renderSectionTitle(state, geometry.inbox, title);
    for (companion.inbox[0..shown], 0..) |*row, index| {
        const rect = rowRect(geometry.inbox, index, INBOX_ROW_HEIGHT);
        if (rect.y + rect.h > geometry.inbox.y + geometry.inbox.h + 1.0) break;
        renderInboxRow(state, rect, row);
    }
}

/// One needs-you card: status dot, "<state>: <chat>", detail, and Open.
fn renderInboxRow(state: *runtime.AppState, rect: palette.Rect, row: *const controller.ChatRow) void {
    const s = companionScale();
    const chrome = theme.companionChrome();
    {
        const accent = attentionColor(chrome, row.attention);
        queuePanel(state, rect, color(opaqueOver(surface(), theme.withAlpha(accent, 22))), color(opaqueOver(surface(), theme.withAlpha(accent, 90))), 10.0 * s, 1.0 * s);
        queueRoundedRect(state, .{ .x = rect.x + 12.0 * s, .y = rect.y + 13.0 * s, .w = 8.0 * s, .h = 8.0 * s }, color(accent), 4.0 * s);
        const pill_w = 54.0 * s;
        const text_x = rect.x + 28.0 * s;
        const text_w = @max(rect.w - (text_x - rect.x) - pill_w - 18.0 * s, 0.0);
        const label = framePrint(state, "{s}: {s}", .{ row.attention.label(), row.title.slice() });
        queueBoldText(state, .{ .x = text_x, .y = rect.y + 6.0 * s, .w = text_w, .h = 17.0 * s }, truncatedText(state, .ui_bold, 12.0 * s, text_w, label), color(chrome.text), 12.0 * s, rect);
        queueText(state, .{ .x = text_x, .y = rect.y + 24.0 * s, .w = text_w, .h = 15.0 * s }, truncatedText(state, .ui, META_FONT * s, text_w, row.detail.slice()), color(chrome.text_muted), META_FONT * s, rect);
        const pill: palette.Rect = .{ .x = rect.x + rect.w - pill_w - 10.0 * s, .y = rect.y + (rect.h - 24.0 * s) * 0.5, .w = pill_w, .h = 24.0 * s };
        queuePanel(state, pill, color(surface()), color(chrome.border), 8.0 * s, 1.0 * s);
        queueCenteredText(state, pill, "Open", color(chrome.text), 11.0 * s, .ui_bold, pill);
    }
}

// Crew: chats this companion delegated to. A one-line summary header that
// toggles the list; open, the list leads with what needs the user and what
// runs, folds finished rows into "N done", and ends with "Show all" when
// auto-tidy hid anything. Expanded, it sits in its own right-hand column.
fn renderCrew(state: *runtime.AppState, geometry: Geometry) void {
    const companion = &state.companion_controller;
    const section = geometry.crew;
    if (companion.crew_count == 0 or section.w <= 0.0 or section.h <= 0.0) return;
    const s = companionScale();
    const chrome = theme.companionChrome();
    const column = geometry.crew_column;
    if (column.w > 0.0) {
        // Hairline between the conversation and the crew column, like the
        // linked-chats drawer's edge.
        queueRect(state, .{ .x = column.x, .y = column.y, .w = snappedStroke(1.0 * s), .h = column.h }, color(hairline()));
    }

    const header = crewHeaderRect(section);
    const chevron = 11.0 * s;
    queueIcon(state, .{ .x = header.x + 2.0 * s, .y = header.y + (header.h - chevron) * 0.5, .w = chevron, .h = chevron }, if (companion.crew_list_open) NF_COD_CHEVRON_DOWN else NF_COD_CHEVRON_RIGHT, color(chrome.text_subtle), header);
    const title_x = header.x + 2.0 * s + chevron + 6.0 * s;
    const title_w = @max(header.x + header.w - title_x, 0.0);
    queueBoldText(state, .{ .x = title_x, .y = header.y + (header.h - 15.0 * s) * 0.5, .w = title_w, .h = 15.0 * s }, truncatedText(state, .ui_bold, 10.5 * s, title_w, crewSummaryText(state)), color(chrome.text_subtle), 10.5 * s, header);

    const lines = crewLinesNow(state);
    for (lines.lines[0..lines.count], 0..) |line, index| {
        const rect = crewLineRect(section, index);
        if (!crewLineFits(section, rect)) break;
        switch (line.kind) {
            .row => renderCrewRow(state, rect, &companion.crew[line.row]),
            .done_fold => renderCrewDoneFold(state, rect, lines.done_count),
            .show_all => {
                const label = if (companion.crew_show_all) "Hide older" else framePrint(state, "Show all · {d} older", .{lines.tidied_count});
                const text_w = @max(rect.w - 20.0 * s, 0.0);
                queueBoldText(state, .{ .x = rect.x + 10.0 * s, .y = rect.y + (rect.h - 15.0 * s) * 0.5, .w = text_w, .h = 15.0 * s }, truncatedText(state, .ui_bold, 12.0 * s, text_w, label), color(chrome.accent), 12.0 * s, rect);
            },
        }
    }
}

/// "CREW · 5 — 1 needs you · 1 running · 3 done"; zero counts are left out.
fn crewSummaryText(state: *runtime.AppState) []const u8 {
    const summary = state.companion_controller.crewSummary();
    var buffer: [160]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    writer.print("CREW · {d}", .{summary.total}) catch {};
    var first = true;
    const parts = [_]struct { count: usize, label: []const u8 }{
        .{ .count = summary.needs_you, .label = "needs you" },
        .{ .count = summary.running, .label = "running" },
        .{ .count = summary.done, .label = "done" },
        .{ .count = summary.idle, .label = "idle" },
    };
    for (parts) |part| {
        if (part.count == 0) continue;
        writer.print("{s}{d} {s}", .{ if (first) " — " else " · ", part.count, part.label }) catch {};
        first = false;
    }
    return framePrint(state, "{s}", .{writer.buffered()});
}

/// One-line crew row: status dot, title, muted provider, status chip.
fn renderCrewRow(state: *runtime.AppState, rect: palette.Rect, row: *const controller.ChatRow) void {
    const s = companionScale();
    const chrome = theme.companionChrome();
    const accent = attentionColor(chrome, row.attention);
    queuePanel(state, rect, color(chrome.surface_deep), color(hairline()), 8.0 * s, 1.0 * s);
    const dot = 8.0 * s;
    queueRoundedRect(state, .{ .x = rect.x + 10.0 * s, .y = rect.y + (rect.h - dot) * 0.5, .w = dot, .h = dot }, color(accent), dot * 0.5);
    const status = row.attention.label();
    const chip_h = 18.0 * s;
    const chip_w = text_measure.textWidth(.ui_bold, 11.5 * s, status) + 14.0 * s;
    const chip: palette.Rect = .{ .x = rect.x + rect.w - chip_w - 6.0 * s, .y = rect.y + (rect.h - chip_h) * 0.5, .w = chip_w, .h = chip_h };
    queueRoundedRect(state, chip, color(opaqueOver(chrome.surface_deep, theme.withAlpha(accent, 40))), chip_h * 0.5);
    queueCenteredText(state, chip, status, color(accent), 11.5 * s, .ui_bold, chip);

    const text_x = rect.x + 26.0 * s;
    const available = @max(chip.x - 8.0 * s - text_x, 0.0);
    const title_font = 11.5 * s;
    const provider_font = 11.5 * s;
    const provider = row.provider.slice();
    const provider_w = if (provider.len > 0) text_measure.textWidth(.ui, provider_font, provider) else 0.0;
    const gap = 6.0 * s;
    // The provider label drops out before the title shrinks below ~3 words.
    const shows_provider = provider_w > 0.0 and available - provider_w - gap >= 64.0 * s;
    const title_room = if (shows_provider) available - provider_w - gap else available;
    const title = truncatedText(state, .ui_bold, title_font, title_room, row.title.slice());
    const title_w = @min(text_measure.textWidth(.ui_bold, title_font, title), title_room);
    const text_y = rect.y + (rect.h - 16.0 * s) * 0.5;
    queueBoldText(state, .{ .x = text_x, .y = text_y, .w = title_room, .h = 16.0 * s }, title, color(chrome.text), title_font, rect);
    if (shows_provider) {
        queueText(state, .{ .x = text_x + title_w + gap, .y = text_y + 1.0 * s, .w = provider_w + 1.0, .h = 15.0 * s }, provider, color(chrome.text_subtle), provider_font, rect);
    }
}

/// "N done" fold with its chevron and the "Clear done" button.
fn renderCrewDoneFold(state: *runtime.AppState, rect: palette.Rect, done_count: usize) void {
    const s = companionScale();
    const chrome = theme.companionChrome();
    queuePanel(state, rect, color(surface()), color(hairline()), 8.0 * s, 1.0 * s);
    const chevron = 11.0 * s;
    queueIcon(state, .{ .x = rect.x + 9.0 * s, .y = rect.y + (rect.h - chevron) * 0.5, .w = chevron, .h = chevron }, if (state.companion_controller.crew_done_open) NF_COD_CHEVRON_DOWN else NF_COD_CHEVRON_RIGHT, color(chrome.text_subtle), rect);
    const button = crewClearButton(rect);
    const text_x = rect.x + 26.0 * s;
    const text_w = @max(button.x - 8.0 * s - text_x, 0.0);
    queueBoldText(state, .{ .x = text_x, .y = rect.y + (rect.h - 16.0 * s) * 0.5, .w = text_w, .h = 16.0 * s }, truncatedText(state, .ui_bold, 12.0 * s, text_w, framePrint(state, "{d} done", .{done_count})), color(chrome.text_muted), 12.0 * s, rect);
    queuePanel(state, button, color(chrome.surface_deep), color(chrome.border), 7.0 * s, 1.0 * s);
    queueCenteredText(state, button, CREW_CLEAR_LABEL, color(chrome.text_muted), 10.5 * s, .ui_bold, button);
}

/// Hover help for the crew: what the header, fold, and buttons do, and the
/// preview line a row no longer prints.
fn crewTooltipAt(state: *runtime.AppState, geometry: Geometry, x: f32, y: f32) ?struct { target: palette.Rect, label: []const u8 } {
    const companion = &state.companion_controller;
    const section = geometry.crew;
    if (section.w <= 0.0 or section.h <= 0.0 or !pointInRect(section, x, y)) return null;
    const header = crewHeaderRect(section);
    if (pointInRect(header, x, y)) return .{ .target = header, .label = if (companion.crew_list_open) "Hide crew" else "Show crew" };
    const lines = crewLinesNow(state);
    for (lines.lines[0..lines.count], 0..) |line, index| {
        const rect = crewLineRect(section, index);
        if (!crewLineFits(section, rect)) break;
        if (!pointInRect(rect, x, y)) continue;
        return switch (line.kind) {
            .row => blk: {
                const preview = companion.crew[line.row].detail.slice();
                if (preview.len == 0) break :blk null;
                const max_w = @max(@min(CREW_TOOLTIP_MAX * companionScale(), geometry.window.w - 24.0 * companionScale()), 0.0);
                break :blk .{ .target = rect, .label = truncatedText(state, .ui, 11.0 * companionScale(), max_w, singleLineText(state, preview)) };
            },
            .done_fold => if (pointInRect(crewClearButton(rect), x, y))
                .{ .target = crewClearButton(rect), .label = "Unlink finished chats from this conversation" }
            else
                .{ .target = rect, .label = if (companion.crew_done_open) "Hide finished" else "Show finished" },
            .show_all => .{ .target = rect, .label = if (companion.crew_show_all) "Hide chats you opened or that finished over a day ago" else "Show chats you opened or that finished over a day ago" },
        };
    }
    return null;
}

fn renderCrewTooltip(state: *runtime.AppState, geometry: Geometry) void {
    const tip = crewTooltipAt(state, geometry, state.transcript_controller.palette_mouse_x, state.transcript_controller.palette_mouse_y) orelse return;
    renderTooltip(state, geometry.window, tip.target, tip.label);
}

// ---- sidecar composer crew strip --------------------------------------------

const CREW_STRIP_H: f32 = 30.0;
const CREW_STRIP_GAP: f32 = 6.0;
const CREW_STRIP_AVATAR: f32 = 18.0;
const CREW_STRIP_AVATAR_LOGO: f32 = 11.0;
const CREW_STRIP_AVATAR_OVERLAP: f32 = 5.0;
const CREW_STRIP_AVATAR_MAX: usize = 3;
const CREW_STRIP_POPOVER_ROW_H: f32 = 30.0;
const CREW_STRIP_POPOVER_MAX_ROWS: usize = 8;
const CREW_STRIP_POPOVER_MAX_W: f32 = 360.0;

fn crewStripRowActive(attention: controller.Attention) bool {
    return attention == .running or attention == .approval or attention == .blocked;
}

fn crewStripStatusLabel(attention: controller.Attention) []const u8 {
    return switch (attention) {
        .running => "Working",
        .approval => "Needs you",
        .blocked => "Blocked",
        .done => "Done",
        .failed => "Failed",
        .idle => "Idle",
    };
}

fn crewStripRingColor(state: *runtime.AppState, attention: controller.Attention) [4]f32 {
    return switch (attention) {
        .running => blk: {
            if (state.app_config.reduced_motion.companion) break :blk theme.withAlpha(theme.accent(), 200);
            state.sidebar_pulse_animating = true;
            const pulse = theme.activityPulse(profiler.nowNs());
            break :blk theme.withAlpha(theme.accent(), @intFromFloat(140.0 + (0.35 + 0.65 * pulse) * 115.0));
        },
        .approval, .blocked => theme.warning(),
        .done => theme.withAlpha(theme.statusSuccess(), 150),
        .failed => theme.statusFailed(),
        .idle => theme.COLOR_TEXT_SUBTLE,
    };
}

fn crewStripElapsedLabel(buf: []u8, row: *const controller.ChatRow, now_ms: i64) []const u8 {
    if (crewStripRowActive(row.attention) and row.started_at_ms > 0) {
        const elapsed_ms = @max(now_ms - row.started_at_ms, 0);
        const total_seconds: u64 = @intCast(@divTrunc(elapsed_ms, std.time.ms_per_s));
        const hours = total_seconds / 3600;
        const minutes = (total_seconds / 60) % 60;
        const seconds = total_seconds % 60;
        if (hours > 0) return std.fmt.bufPrint(buf, "{d}:{d:0>2}:{d:0>2}", .{ hours, minutes, seconds }) catch "0:00";
        return std.fmt.bufPrint(buf, "{d}:{d:0>2}", .{ minutes, seconds }) catch "0:00";
    }
    if (row.updated_at_ms <= 0) return "";
    const elapsed_s = @max(@as(i64, 0), @divTrunc(now_ms - row.updated_at_ms, std.time.ms_per_s));
    if (elapsed_s < 60) return "now";
    if (elapsed_s < 3600) return std.fmt.bufPrint(buf, "{d}m ago", .{@divFloor(elapsed_s, 60)}) catch "";
    if (elapsed_s < 86_400) return std.fmt.bufPrint(buf, "{d}h ago", .{@divFloor(elapsed_s, 3600)}) catch "";
    return std.fmt.bufPrint(buf, "{d}d ago", .{@divFloor(elapsed_s, 86_400)}) catch "";
}

fn collectCrewStripActiveRows(companion: *const controller, out: *[CREW_STRIP_AVATAR_MAX]usize) usize {
    var count: usize = 0;
    for (companion.crew[0..companion.crew_count], 0..) |row, idx| {
        if (!crewStripRowActive(row.attention)) continue;
        if (count < out.len) out[count] = idx;
        count += 1;
        if (count == out.len) break;
    }
    return count;
}

fn collectCrewStripRows(companion: *const controller, out: *[CREW_STRIP_POPOVER_MAX_ROWS]usize) usize {
    var count: usize = 0;
    // Active rows first (already ranked by urgency in `setCrew`), then settled rows.
    for (companion.crew[0..companion.crew_count], 0..) |row, idx| {
        if (!crewStripRowActive(row.attention)) continue;
        if (count == out.len) return count;
        out[count] = idx;
        count += 1;
    }
    for (companion.crew[0..companion.crew_count], 0..) |row, idx| {
        if (crewStripRowActive(row.attention)) continue;
        if (count == out.len) return count;
        out[count] = idx;
        count += 1;
    }
    return count;
}

fn crewStripCapsuleRect(state: *runtime.AppState, strip: palette.Rect) palette.Rect {
    if (strip.w <= 0.0 or strip.h <= 0.0) return .{};
    const companion = &state.companion_controller;
    const counts = companion.activeCrewCounts();
    const total_active = counts.totalActive();
    if (total_active == 0) return .{};
    const s = companionScale();
    const avatar = CREW_STRIP_AVATAR * s;
    const avatar_step = avatar - CREW_STRIP_AVATAR_OVERLAP * s;
    const avatar_count = @min(total_active, CREW_STRIP_AVATAR_MAX);
    const avatars_w = if (avatar_count == 0) 0.0 else avatar + avatar_step * @as(f32, @floatFromInt(avatar_count - 1));
    const label_font = 12.0 * s;
    const meta_font = 11.5 * s;
    var more_buf: [16]u8 = undefined;
    const more = if (total_active > CREW_STRIP_AVATAR_MAX) (std.fmt.bufPrint(&more_buf, "+{d}", .{total_active - CREW_STRIP_AVATAR_MAX}) catch "") else "";
    const more_w = if (more.len > 0) 4.0 * s + text_measure.textWidth(.ui, meta_font, more) else 0.0;
    var label_buf: [80]u8 = undefined;
    const label_raw = controller.formatCrewStripLabel(&label_buf, counts.working, counts.needs_you);
    const pad_l = 8.0 * s;
    const pad_r = 10.0 * s;
    const gap = 7.0 * s;
    const chevron_w = 11.0 * s;
    const base_w = pad_l + avatars_w + more_w + gap + 6.0 * s + chevron_w + pad_r;
    const label_max = @max(strip.w - base_w, 0.0);
    const label_w = @min(@ceil(text_measure.textWidth(.ui_bold, label_font, label_raw)) + 2.0, label_max);
    const capsule_w = @min(base_w + label_w, strip.w);
    return snappedRect(.{
        .x = strip.x + (strip.w - capsule_w) * 0.5,
        .y = strip.y,
        .w = capsule_w,
        .h = strip.h,
    });
}

fn crewStripPopoverRect(state: *runtime.AppState, geometry: Geometry, row_count: usize) palette.Rect {
    if (row_count == 0 or geometry.crew_strip.h <= 0.0) return .{};
    const s = companionScale();
    const pad = 6.0 * s;
    const row_h = CREW_STRIP_POPOVER_ROW_H * s;
    const capsule = crewStripCapsuleRect(state, geometry.crew_strip);
    const max_w = @max(geometry.panel.w - 16.0 * s, 0.0);
    const w = @min(@min(CREW_STRIP_POPOVER_MAX_W * s, @max(geometry.crew_strip.w, 220.0 * s)), max_w);
    const h = pad * 2.0 + row_h * @as(f32, @floatFromInt(row_count));
    const min_x = geometry.panel.x + 8.0 * s;
    const max_x = @max(geometry.panel.x + geometry.panel.w - 8.0 * s - w, min_x);
    const x = std.math.clamp(capsule.x + capsule.w * 0.5 - w * 0.5, min_x, max_x);
    const y = @max(geometry.header.y + geometry.header.h + 6.0 * s, geometry.crew_strip.y - 6.0 * s - h);
    return snappedRect(.{ .x = x, .y = y, .w = w, .h = h });
}

fn crewStripRowRect(popover: palette.Rect, index: usize) palette.Rect {
    const s = companionScale();
    const pad = 6.0 * s;
    const row_h = CREW_STRIP_POPOVER_ROW_H * s;
    return snappedRect(.{
        .x = popover.x + pad,
        .y = popover.y + pad + row_h * @as(f32, @floatFromInt(index)),
        .w = @max(popover.w - pad * 2.0, 0.0),
        .h = row_h,
    });
}

fn registerCrewStripHits(state: *runtime.AppState, geometry: Geometry) void {
    const companion = &state.companion_controller;
    if (geometry.crew_strip.h <= 0.0 or companion.menu != .none) return;
    const capsule = crewStripCapsuleRect(state, geometry.crew_strip);
    addTabHit(companion, capsule, .crew_strip_toggle, 0);
    if (!companion.crew_strip_open) return;
    var indices: [CREW_STRIP_POPOVER_MAX_ROWS]usize = undefined;
    const rows = collectCrewStripRows(companion, &indices);
    if (rows == 0) return;
    const popover = crewStripPopoverRect(state, geometry, rows);
    companion.addHit(popover, .panel);
    for (indices[0..rows], 0..) |crew_idx, i| {
        addTabHit(companion, crewStripRowRect(popover, i), .crew_open, crew_idx);
    }
}

fn moveCrewStripPopoverFocus(companion: *const controller, key: palette.event.Keycode) ?controller.SheetStop {
    var row_stops: [CREW_STRIP_POPOVER_MAX_ROWS]controller.SheetStop = undefined;
    var count: usize = 0;
    for (companion.main_stops[0..companion.main_stop_count]) |stop| {
        if (stop.action != .crew_open) continue;
        if (count == row_stops.len) break;
        row_stops[count] = stop;
        count += 1;
    }
    if (count == 0) return null;
    const current: ?usize = if (companion.main_focus) |focus| blk: {
        for (row_stops[0..count], 0..) |stop, idx| {
            if (stop.action == focus.action and stop.index == focus.index) break :blk idx;
        }
        break :blk null;
    } else null;
    const next_idx: usize = switch (key) {
        .home => 0,
        .end => count - 1,
        .up => if (current) |i| (i + count - 1) % count else count - 1,
        else => if (current) |i| (i + 1) % count else 0,
    };
    return row_stops[next_idx];
}

fn drawCrewStripProviderAvatar(
    state: *runtime.AppState,
    rect: palette.Rect,
    row: *const controller.ChatRow,
    cutout: [4]f32,
    clip: palette.Rect,
) void {
    const s = companionScale();
    const snapped = snappedRect(rect);
    const ring_w = snappedStroke(1.5 * s);
    const sep = snappedStroke(2.0 * s);
    const outer = snappedRect(.{ .x = snapped.x - sep, .y = snapped.y - sep, .w = snapped.w + sep * 2.0, .h = snapped.h + sep * 2.0 });
    queueRoundedRectClipped(state, outer, color(cutout), outer.w * 0.5, clip);
    const ring_col = color(crewStripRingColor(state, row.attention));
    state.palette_overlay_batch.panelClipped(state.allocator, snapped, color(theme.COLOR_PANEL_ALT), ring_col, snapped.w * 0.5, ring_w, snappedRect(nonNegativeRect(clip))) catch {};

    var drew_logo = false;
    if (std.meta.stringToEnum(runtime.Provider, row.provider.slice())) |provider| {
        if (state.providerLogoTexture(provider)) |cached| {
            if (cached.valid and cached.texture_id != 0 and cached.width > 0 and cached.height > 0) {
                const logo = CREW_STRIP_AVATAR_LOGO * s;
                const fw: f32 = @floatFromInt(cached.width);
                const fh: f32 = @floatFromInt(cached.height);
                const fit_scale = @min(logo / fw, logo / fh);
                const dw = fw * fit_scale;
                const dh = fh * fit_scale;
                const img_rect = snappedRect(.{
                    .x = snapped.x + (snapped.w - dw) * 0.5,
                    .y = snapped.y + (snapped.h - dh) * 0.5,
                    .w = dw,
                    .h = dh,
                });
                const tint = theme.providerLogoTint(@tagName(provider));
                state.palette_overlay_batch.image(
                    state.allocator,
                    img_rect,
                    palette.TextureId.init(cached.texture_id),
                    .{ .x = 0.0, .y = 0.0, .w = 1.0, .h = 1.0 },
                    .{ .r = tint[0], .g = tint[1], .b = tint[2], .a = tint[3] },
                    snappedRect(nonNegativeRect(clip)),
                ) catch {};
                drew_logo = true;
            }
        }
    }
    if (!drew_logo) {
        const dot = 6.0 * s;
        queueRoundedRectClipped(
            state,
            snappedRect(.{ .x = snapped.x + (snapped.w - dot) * 0.5, .y = snapped.y + (snapped.h - dot) * 0.5, .w = dot, .h = dot }),
            ring_col,
            dot * 0.5,
            clip,
        );
    }
}

fn renderCrewStrip(state: *runtime.AppState, geometry: Geometry) void {
    // Region: sidecar composer crew strip (stacked provider avatars, active counts, chevron).
    if (geometry.crew_strip.h <= 0.0 or state.companion_controller.menu != .none) return;
    const companion = &state.companion_controller;
    const counts = companion.activeCrewCounts();
    const total_active = counts.totalActive();
    if (total_active == 0) return;
    const s = companionScale();
    const chrome = theme.companionChrome();
    const capsule = crewStripCapsuleRect(state, geometry.crew_strip);
    if (capsule.w <= 0.0 or capsule.h <= 0.0) return;

    const stroke = snappedStroke(1.0 * s);
    const hovered = pointInRect(capsule, state.transcript_controller.palette_mouse_x, state.transcript_controller.palette_mouse_y);
    const base_fill = theme.COLOR_PANEL;
    const fill = if (companion.crew_strip_open)
        theme.mix(base_fill, theme.COLOR_WHITE, 22.0 / 255.0)
    else if (hovered)
        theme.mix(base_fill, theme.COLOR_WHITE, 14.0 / 255.0)
    else
        base_fill;
    const spread = 2.5 * s;
    queueRoundedRect(
        state,
        .{ .x = capsule.x - spread, .y = capsule.y - spread + 1.5 * s, .w = capsule.w + spread * 2.0, .h = capsule.h + spread * 2.0 },
        color(.{ 0.0, 0.0, 0.0, 0.22 }),
        capsule.h * 0.5 + spread,
    );
    state.palette_overlay_batch.panel(state.allocator, capsule, color(fill), color(theme.border()), capsule.h * 0.5, stroke) catch {};

    const cy = capsule.y + capsule.h * 0.5;
    const avatar = CREW_STRIP_AVATAR * s;
    const avatar_step = avatar - CREW_STRIP_AVATAR_OVERLAP * s;
    var active_indices: [CREW_STRIP_AVATAR_MAX]usize = undefined;
    const avatar_count = collectCrewStripActiveRows(companion, &active_indices);
    var x = capsule.x + 8.0 * s;
    for (active_indices[0..avatar_count]) |crew_idx| {
        drawCrewStripProviderAvatar(state, .{ .x = x, .y = cy - avatar * 0.5, .w = avatar, .h = avatar }, &companion.crew[crew_idx], fill, capsule);
        x += avatar_step;
    }
    const avatars_w = if (avatar_count == 0) 0.0 else avatar + avatar_step * @as(f32, @floatFromInt(avatar_count - 1));
    x = capsule.x + 8.0 * s + avatars_w;
    const meta_font = 11.5 * s;
    if (total_active > CREW_STRIP_AVATAR_MAX) {
        var more_buf: [16]u8 = undefined;
        const more = std.fmt.bufPrint(&more_buf, "+{d}", .{total_active - CREW_STRIP_AVATAR_MAX}) catch "";
        if (more.len > 0) {
            x += 4.0 * s;
            const more_w = text_measure.textWidth(.ui, meta_font, more);
            queueText(state, .{ .x = x, .y = cy - meta_font * 0.7, .w = more_w + 1.0, .h = meta_font * 1.4 }, framePrint(state, "{s}", .{more}), color(chrome.text_muted), meta_font, capsule);
            x += more_w;
        }
    }
    x += 7.0 * s;
    const chevron_w = 11.0 * s;
    const label_font = 12.0 * s;
    const label_max = @max(capsule.x + capsule.w - 10.0 * s - chevron_w - 6.0 * s - x, 0.0);
    var label_buf: [80]u8 = undefined;
    const label_raw = framePrint(state, "{s}", .{controller.formatCrewStripLabel(&label_buf, counts.working, counts.needs_you)});
    const label = truncatedText(state, .ui_bold, label_font, label_max, label_raw);
    const label_color = if (counts.needs_you > 0) theme.warning() else chrome.text;
    queueBoldText(state, .{ .x = x, .y = cy - label_font * 0.7, .w = label_max, .h = label_font * 1.4 }, label, color(label_color), label_font, capsule);
    queueIcon(
        state,
        .{ .x = capsule.x + capsule.w - 10.0 * s - chevron_w, .y = cy - chevron_w * 0.5, .w = chevron_w, .h = chevron_w },
        if (companion.crew_strip_open) NF_COD_CHEVRON_DOWN else NF_COD_CHEVRON_RIGHT,
        color(chrome.text_subtle),
        capsule,
    );
}

fn renderCrewStripPopover(state: *runtime.AppState, geometry: Geometry) void {
    // Region: compact expandable crew list floating directly above the sidecar composer strip.
    const companion = &state.companion_controller;
    if (!companion.crew_strip_open or geometry.crew_strip.h <= 0.0 or companion.menu != .none) return;
    var indices: [CREW_STRIP_POPOVER_MAX_ROWS]usize = undefined;
    const rows = collectCrewStripRows(companion, &indices);
    if (rows == 0) return;

    const s = companionScale();
    const chrome = theme.companionChrome();
    const popover = crewStripPopoverRect(state, geometry, rows);
    const radius = 10.0 * s;
    const stroke = snappedStroke(1.0 * s);
    const spread = 3.0 * s;
    queueRoundedRect(
        state,
        .{ .x = popover.x - spread, .y = popover.y - spread + 2.0 * s, .w = popover.w + spread * 2.0, .h = popover.h + spread * 2.0 },
        color(.{ 0.0, 0.0, 0.0, 0.28 }),
        radius + spread,
    );
    state.palette_overlay_batch.panel(state.allocator, popover, color(theme.COLOR_PANEL), color(theme.border()), radius, stroke) catch {};

    const mx = state.transcript_controller.palette_mouse_x;
    const my = state.transcript_controller.palette_mouse_y;
    const now_ms = platform_runtime.unixTimestampMs();
    const pad_x = 8.0 * s;
    const row_avatar = CREW_STRIP_AVATAR * s;
    const title_font = 12.0 * s;
    const status_font = 11.0 * s;

    for (indices[0..rows], 0..) |crew_idx, i| {
        const row_rect = crewStripRowRect(popover, i);
        const row = &companion.crew[crew_idx];
        const hovered = pointInRect(row_rect, mx, my);
        if (hovered) {
            queueRoundedRectClipped(state, row_rect, color(theme.withAlpha(theme.COLOR_WHITE, 18)), 7.0 * s, popover);
        }
        const ry = row_rect.y + row_rect.h * 0.5;
        drawCrewStripProviderAvatar(
            state,
            .{ .x = row_rect.x + pad_x, .y = ry - row_avatar * 0.5, .w = row_avatar, .h = row_avatar },
            row,
            theme.COLOR_PANEL,
            popover,
        );

        var time_buf: [32]u8 = undefined;
        const time_text = crewStripElapsedLabel(&time_buf, row, now_ms);
        const time_w = if (time_text.len > 0) text_measure.textWidth(.ui, status_font, time_text) else 0.0;
        const status_text = crewStripStatusLabel(row.attention);
        const status_w = text_measure.textWidth(.ui, status_font, status_text);
        const status_color = if (crewStripRowActive(row.attention))
            crewStripRingColor(state, row.attention)
        else if (row.attention == .done)
            chrome.text_subtle
        else if (row.attention == .failed)
            theme.statusFailed()
        else
            chrome.text_subtle;

        var right_x = row_rect.x + row_rect.w - pad_x;
        if (time_w > 0.0) {
            right_x -= time_w;
            queueText(state, .{ .x = right_x, .y = ry - status_font * 0.7, .w = time_w + 1.0, .h = status_font * 1.4 }, framePrint(state, "{s}", .{time_text}), color(chrome.text_subtle), status_font, popover);
            right_x -= 7.0 * s;
        }
        right_x -= status_w;
        queueText(state, .{ .x = right_x, .y = ry - status_font * 0.7, .w = status_w + 1.0, .h = status_font * 1.4 }, status_text, color(status_color), status_font, popover);

        const title_x = row_rect.x + pad_x + row_avatar + 8.0 * s;
        const title_max = @max(right_x - 8.0 * s - title_x, 0.0);
        const title = truncatedText(state, .ui, title_font, title_max, row.title.slice());
        const title_color = if (!crewStripRowActive(row.attention) and !hovered) chrome.text_muted else chrome.text;
        queueText(state, .{ .x = title_x, .y = ry - title_font * 0.7, .w = title_max, .h = title_font * 1.4 }, title, color(title_color), title_font, popover);
    }
}

fn errorMessage(state: *runtime.AppState) []const u8 {
    const companion = &state.companion_controller;
    if (companion.ui_error) |message| return message;
    if (state.companion_roster.activeConst()) |entry| if (entry.is_remote) {
        if (state.remote_companion_sync.outbox.failure(entry)) |message| return message;
    };
    const frame = &companion.presentation;
    if (frame.provider_error.slice().len > 0) return frame.provider_error.slice();
    if (frame.control_error.slice().len > 0) return frame.control_error.slice();
    return "";
}

fn renderErrorStrip(state: *runtime.AppState, geometry: Geometry) void {
    const message = errorMessage(state);
    if (message.len == 0 or geometry.error_strip.h <= 0.0) return;
    const s = companionScale();
    const chrome = theme.companionChrome();
    const rect = geometry.error_strip;
    queuePanel(state, rect, color(opaqueOver(surface(), chrome.failure_card)), color(opaqueOver(surface(), chrome.failure_border)), 8.0 * s, 1.0 * s);
    const text_w = @max(rect.w - 20.0 * s, 0.0);
    queueText(state, .{ .x = rect.x + 10.0 * s, .y = rect.y + (rect.h - 16.0 * s) * 0.5, .w = text_w, .h = 16.0 * s }, truncatedText(state, .ui, 12.0 * s, text_w, singleLineText(state, message)), color(chrome.failure_fg), 12.0 * s, rect);
}

// Welcome-back offer: one click asks the companion for a recap.
fn renderRecap(state: *runtime.AppState, geometry: Geometry) void {
    const companion = &state.companion_controller;
    if (!companion.recap_available or geometry.recap.h <= 0.0) return;
    const s = companionScale();
    const chrome = theme.companionChrome();
    const rect = geometry.recap;
    queuePanel(state, rect, color(opaqueOver(surface(), chrome.ready_fill)), color(opaqueOver(surface(), theme.withAlpha(chrome.accent, 90))), 10.0 * s, 1.0 * s);
    const text_w = @max(rect.w - 120.0 * s, 0.0);
    const label = framePrint(state, "Welcome back · away {d} min", .{companion.recap_minutes});
    queueBoldText(state, .{ .x = rect.x + 12.0 * s, .y = rect.y + (rect.h - 17.0 * s) * 0.5, .w = text_w, .h = 17.0 * s }, truncatedText(state, .ui_bold, 11.5 * s, text_w, label), color(chrome.text), 11.5 * s, rect);
    const pill: palette.Rect = .{ .x = rect.x + rect.w - 108.0 * s, .y = rect.y + (rect.h - 24.0 * s) * 0.5, .w = 98.0 * s, .h = 24.0 * s };
    queueRoundedRect(state, pill, color(chrome.accent), 8.0 * s);
    queueCenteredText(state, pill, "Catch me up", color(chrome.accent_fg), 11.0 * s, .ui_bold, pill);
}

/// What the approval card showed last. Its buttons answer only that request.
var drawn_approval: struct { key: ?u64 = null, cut: bool = true } = .{};

fn answerApproval(state: *runtime.AppState, decision: @import("headless").provider_types.ApprovalDecision) void {
    // Already answered: the card only waits for the daemon to clear it.
    const key = drawn_approval.key orelse return;
    state.companion_controller.ui_error = state.resolveCurrentCompanionApproval(decision, key).failure();
}

// The companion's own pending approval, pinned above the composer.
fn renderApproval(state: *runtime.AppState, geometry: Geometry) void {
    const frame = &state.companion_controller.presentation;
    if (!frame.has_approval or geometry.approval.h <= 0.0) return;
    const buttons = approvalButtons(geometry.approval);
    renderApprovalCard(state, geometry.approval, buttons[0], buttons[1]);
}

/// Approval card with Deny / Approve (the conversation's and the Needs-you tab's).
/// When it doesn't show all of the request, the second button opens the chat.
fn renderApprovalCard(state: *runtime.AppState, card: palette.Rect, deny: palette.Rect, approve: palette.Rect) void {
    const frame = &state.companion_controller.presentation;
    const s = companionScale();
    const chrome = theme.companionChrome();
    queuePanel(state, card, color(opaqueOver(surface(), chrome.approval_card)), color(opaqueOver(surface(), chrome.approval_border)), 10.0 * s, 1.0 * s);
    const text_w = @max(card.w - 24.0 * s, 0.0);
    const title = if (frame.approval_title.slice().len > 0) frame.approval_title.slice() else "Approval needed";
    queueBoldText(state, .{ .x = card.x + 12.0 * s, .y = card.y + 9.0 * s, .w = text_w, .h = 17.0 * s }, truncatedText(state, .ui_bold, 12.0 * s, text_w, singleLineText(state, title)), color(chrome.approval_title), 12.0 * s, card);
    const request: wrapped_lines.Short = wrapped_lines.shortAlloc(state.palette_frame_text_arena.allocator(), .ui, META_FONT * s, frame.approval_body.slice(), text_w, APPROVAL_LINES) catch .{ .lines = &.{}, .cut = true };
    drawn_approval = .{ .key = frame.approval_key, .cut = request.cut or frame.approval_cut };
    for (request.lines, 0..) |line, index| {
        queueText(state, .{ .x = card.x + 12.0 * s, .y = card.y + (28.0 + 16.0 * @as(f32, @floatFromInt(index))) * s, .w = text_w, .h = 16.0 * s }, line, color(chrome.approval_body), META_FONT * s, card);
    }
    queuePanel(state, deny, color(surface()), color(chrome.border), 8.0 * s, 1.0 * s);
    queueCenteredText(state, deny, "Deny", color(chrome.text), 11.5 * s, .ui_bold, deny);
    queueRoundedRect(state, approve, color(chrome.warning), 8.0 * s);
    queueCenteredText(state, approve, if (drawn_approval.cut) "Open" else "Approve", color(chrome.warning_fg), 11.5 * s, .ui_bold, approve);
}

fn renderFooter(state: *runtime.AppState, geometry: Geometry) void {
    const chrome = theme.companionChrome();
    const footer = geometry.footer;
    const composer = composerRect(footer);
    if (composer.w <= 0.0 or composer.h <= 0.0) return;
    const divider_inset = snappedStroke(companionScaled(1.0));
    queueRect(state, .{ .x = footer.x + divider_inset, .y = footer.y, .w = @max(footer.w - divider_inset * 2.0, 0.0), .h = companionScaled(1.0) }, color(hairline()));
    state.syncCompanionComposer(composer);
    // The shared composer defaults to the chat layer; inherit the overlay
    // layer or panes would cover it.
    state.companion_composer.z_index = state.palette_overlay_batch.current_z_index;
    var composer_batch: palette.RenderBatch = .{};
    defer composer_batch.deinit(state.allocator);
    state.companion_composer.render(state.allocator, &composer_batch) catch |err| log.warn("failed to render Companion composer: {s}", .{@errorName(err)});
    state.palette_overlay_batch.appendStableBatch(state.allocator, state.palette_frame_text_arena.allocator(), &composer_batch) catch |err| log.warn("failed to stage Companion composer: {s}", .{@errorName(err)});
    if (state.companion_controller.editingSettings()) {
        const s = companionScale();
        const label = if (state.companion_controller.orders_mode) "STANDING ORDERS · Enter to save, Esc to cancel" else "RENAME · Enter to save, Esc to cancel";
        queueBoldText(state, .{ .x = composer.x + 4.0 * s, .y = footer.y - 18.0 * s, .w = composer.w, .h = 15.0 * s }, label, color(chrome.identity_fg), META_FONT * s, geometry.panel);
        state.beginMentionChipHits(.companion);
        companion_mention_hits = .{};
    } else {
        renderCompanionFollowupHint(state);
        state.updateCompanionMentionSearch();
        const chips_h = renderCompanionMentionChips(state, geometry, footer);
        renderCompanionMentionPopup(state, geometry, footer, chips_h);
    }
}

// Mid-turn shortcut hint in the composer's bottom-right corner, matching the
// chat composer's queue/steer hint. Plain chrome: not selectable.
fn renderCompanionFollowupHint(state: *runtime.AppState) void {
    const hint = state.companionFollowupHint() orelse return;
    const s = companionScale();
    const tr = state.companion_composer.textRect();
    const pad = 7.0 * s;
    const font = META_FONT * s;
    const label_h = font * 1.4;
    const max_w = @max(tr.w - pad * 2.0, 1.0 * s);
    // On a narrow sidecar keep the Ask shortcut whole instead of cutting
    // through the second chord.
    const short = if (text_measure.textWidth(.ui, font, hint) + 2.0 * s > max_w) hint[0 .. std.mem.indexOf(u8, hint, " · ") orelse hint.len] else hint;
    const label_w = @min(text_measure.textWidth(.ui, font, short) + 2.0 * s, max_w);
    const prev_z = state.palette_overlay_batch.setZIndex(state.palette_overlay_batch.current_z_index + 2);
    defer state.palette_overlay_batch.restoreZIndex(prev_z);
    queueText(state, .{ .x = tr.x + tr.w - label_w - pad, .y = tr.y + tr.h - label_h - pad * 0.5, .w = label_w, .h = label_h }, short, color(theme.companionChrome().text_muted), font, tr);
}

fn renderCompanionMentionChips(state: *runtime.AppState, geometry: Geometry, footer: palette.Rect) f32 {
    state.beginMentionChipHits(.companion);
    const count = state.draftMentionCountForTarget(.companion);
    if (count == 0) return 0.0;
    const s = companionScale();
    const chrome = theme.companionChrome();
    const chip_h = 26.0 * s;
    const font = 11.5 * s;
    const pad_x = 8.0 * s;
    const icon_sz = 14.0 * s;
    const icon_gap = 5.0 * s;
    const close_sz = 16.0 * s;
    const gap = 6.0 * s;
    const y = footer.y - chip_h - 6.0 * s;
    var x = footer.x + CONTENT_INSET * s;
    const max_x = footer.x + footer.w - CONTENT_INSET * s;
    const mx = state.transcript_controller.palette_mouse_x;
    const my = state.transcript_controller.palette_mouse_y;
    const stroke = @max(@round(1.0 * s), 1.0);

    const prev_z = state.palette_overlay_batch.setZIndex(state.palette_overlay_batch.current_z_index + 4);
    defer state.palette_overlay_batch.restoreZIndex(prev_z);

    var index: usize = 0;
    while (index < count) : (index += 1) {
        const chip = state.draftMentionAtForTarget(.companion, index) orelse break;
        const label = if (chip.subtitle.len > 0)
            framePrint(state, "{s} · {s}", .{ chip.title, chip.subtitle })
        else
            chip.title;
        const natural = text_measure.textWidth(.ui_bold, font, label) + pad_x * 2.0 + icon_sz + icon_gap + close_sz + 4.0 * s;
        const w = @min(natural, @min(220.0 * s, max_x - x));
        if (w < 68.0 * s) break;
        const rect = palette.Rect{ .x = @round(x), .y = @round(y), .w = @round(w), .h = @round(chip_h) };
        const hovered = pointInRect(rect, mx, my);
        const fill = if (hovered) theme.raise(surface(), 0.06) else surface();
        queuePanel(state, rect, color(fill), color(if (hovered) chrome.text_muted else chrome.border), rect.h * 0.5, stroke);

        const icon_rect: palette.Rect = .{ .x = rect.x + pad_x, .y = rect.y + (rect.h - icon_sz) * 0.5, .w = icon_sz, .h = icon_sz };
        if (chip.kind == .companion) {
            if (state.companion_roster.indexForMention(chip.host, chip.companion_id, chip.thread_id)) |r_idx| {
                drawChipAvatar(state, state.companion_roster.entries[r_idx].appearance(), icon_rect, rect);
            } else {
                queueIcon(state, icon_rect, NF_COD_SPARKLE, color(chrome.accent), rect);
            }
        } else {
            queueIcon(state, icon_rect, NF_COD_COMMENT, color(chrome.accent), rect);
        }

        const close_rect: palette.Rect = .{
            .x = @round(rect.x + rect.w - close_sz - 4.0 * s),
            .y = @round(rect.y + (rect.h - close_sz) * 0.5),
            .w = @round(close_sz),
            .h = @round(close_sz),
        };
        const text_x = icon_rect.x + icon_sz + icon_gap;
        const text_w = @max(close_rect.x - text_x - 4.0 * s, 0.0);
        queueBoldText(state, .{ .x = text_x, .y = rect.y + (rect.h - font * 1.3) * 0.5, .w = text_w, .h = font * 1.3 }, truncatedText(state, .ui_bold, font, text_w, label), color(chrome.text), font, rect);

        const close_hovered = pointInRect(close_rect, mx, my);
        if (close_hovered) queueRoundedRect(state, close_rect, color(theme.withAlpha(theme.COLOR_WHITE, 28)), close_sz * 0.5);
        queueCenteredText(state, close_rect, "\u{00D7}", color(if (close_hovered) chrome.text else chrome.text_muted), font, .ui, close_rect);

        const hit_pad = 3.0 * s;
        state.recordMentionChipHit(.companion, .{
            .id = chip.id,
            .rect = rect,
            .remove = .{ .x = close_rect.x - hit_pad, .y = close_rect.y - hit_pad, .w = close_rect.w + hit_pad * 2.0, .h = close_rect.h + hit_pad * 2.0 },
        });
        if (state.file_search_controller.companion_chip_focus) |focused| {
            if (focused == chip.id and state.file_search_controller.companion_chip_focus_visible) {
                const ring_w = @max(1.0, @round(2.0 * s));
                const ring_gap = @max(@round(2.0 * s), ring_w);
                const ring: palette.Rect = .{ .x = rect.x - ring_gap, .y = rect.y - ring_gap, .w = rect.w + ring_gap * 2.0, .h = rect.h + ring_gap * 2.0 };
                queuePanel(state, ring, color(.{ 0.0, 0.0, 0.0, 0.0 }), color(chrome.accent), ring.h * 0.5, ring_w);
            }
        }
        x += w + gap;
    }
    _ = geometry;
    return chip_h + 6.0 * s;
}

fn renderCompanionMentionPopup(state: *runtime.AppState, geometry: Geometry, footer: palette.Rect, chips_h: f32) void {
    companion_mention_hits = .{};
    if (state.companion_controller.menu != .none) return;
    if (!state.companion_composer.focused or !state.hasActiveCompanionMentionSearch()) return;

    const s = companionScale();
    const chrome = theme.companionChrome();
    const items = state.mentionSearchItems();
    const total = items.len;
    const row_h = 34.0 * s;
    const file_row_h = 38.0 * s;
    const pad = 6.0 * s;
    const visible_rows: usize = if (total == 0) 1 else @min(total, MAX_COMPANION_MENTION_ROWS);
    const selected = state.fileSearchSelectedIndex();
    const first_index = if (selected >= visible_rows) selected + 1 - visible_rows else 0;
    const end_index = @min(first_index + visible_rows, total);

    var rows_h: f32 = if (total == 0) row_h else 0.0;
    for (first_index..end_index) |idx| {
        rows_h += if (items[idx].kind == .file) file_row_h else row_h;
    }
    const panel_w = @max(footer.w - CONTENT_INSET * 2.0 * s, 160.0 * s);
    const panel_h = pad * 2.0 + rows_h;
    const panel: palette.Rect = .{
        .x = @round(footer.x + CONTENT_INSET * s),
        .y = @round(@max(geometry.panel.y + 8.0 * s, footer.y - chips_h - 6.0 * s - panel_h)),
        .w = @round(panel_w),
        .h = @round(panel_h),
    };
    companion_mention_hits.panel_rect = panel;

    const prev_z = state.palette_overlay_batch.setZIndex(state.palette_overlay_batch.current_z_index + 8);
    defer state.palette_overlay_batch.restoreZIndex(prev_z);

    _ = context_menu.queuePanel(state, panel);

    if (total == 0) {
        const query = state.file_search_controller.last_query orelse "";
        const msg = if (query.len == 0) "Type to mention a companion, chat, or file…" else "No matching companions, chats, or files";
        const font = 12.5 * s;
        queueText(state, .{ .x = panel.x + pad + 10.0 * s, .y = panel.y + pad + (row_h - font * 1.3) * 0.5, .w = panel.w - pad * 2.0 - 20.0 * s, .h = font * 1.3 }, msg, color(chrome.text_muted), font, panel);
        return;
    }

    const mx = state.transcript_controller.palette_mouse_x;
    const my = state.transcript_controller.palette_mouse_y;
    var row_y = panel.y + pad;
    var vis: usize = 0;
    var idx = first_index;
    while (idx < end_index) : ({
        idx += 1;
        vis += 1;
    }) {
        const item = items[idx];
        const this_h = if (item.kind == .file) file_row_h else row_h;
        const row: palette.Rect = .{ .x = panel.x + pad, .y = row_y, .w = panel.w - pad * 2.0, .h = this_h };
        row_y += this_h;
        companion_mention_hits.row_rects[vis] = row;
        companion_mention_hits.row_indices[vis] = idx;
        companion_mention_hits.row_count = vis + 1;

        const is_sel = idx == selected;
        const hovered = pointInRect(row, mx, my);
        if (is_sel) {
            queueRoundedRect(state, row, color(opaqueOver(surface(), chrome.menu_selected)), 6.0 * s);
        } else if (hovered) {
            queueRoundedRect(state, row, color(opaqueOver(surface(), chrome.menu_hover)), 6.0 * s);
        }

        const icon_box = 20.0 * s;
        const icon_rect: palette.Rect = .{ .x = row.x + 8.0 * s, .y = row.y + (row.h - icon_box) * 0.5, .w = icon_box, .h = icon_box };
        switch (item.kind) {
            .companion => {
                const host_lookup = item.host orelse item.host_id;
                if (state.companion_roster.indexForMention(host_lookup, item.companion_id, item.thread_id orelse "")) |r_idx| {
                    drawChipAvatar(state, state.companion_roster.entries[r_idx].appearance(), icon_rect, panel);
                } else {
                    const gsz = 14.0 * s;
                    queueIcon(state, .{ .x = icon_rect.x + (icon_box - gsz) * 0.5, .y = row.y + (row.h - gsz) * 0.5, .w = gsz, .h = gsz }, NF_COD_SPARKLE, color(chrome.accent), row);
                }
            },
            .chat => {
                const gsz = 14.0 * s;
                queueIcon(state, .{ .x = icon_rect.x + (icon_box - gsz) * 0.5, .y = row.y + (row.h - gsz) * 0.5, .w = gsz, .h = gsz }, NF_COD_COMMENT, color(chrome.text_muted), row);
            },
            .file => {
                const fi = file_icons.forFile(item.title);
                const gsz = 15.0 * s;
                queueIcon(state, .{ .x = icon_rect.x + (icon_box - gsz) * 0.5, .y = row.y + (row.h - gsz) * 0.5, .w = gsz, .h = gsz }, fi.glyph, color(theme.legibleOn(fi.color, surface())), row);
            },
        }

        const text_x = icon_rect.x + icon_box + 8.0 * s;
        const font = 12.5 * s;
        const sub_font = 11.0 * s;
        if (item.kind == .file) {
            const avail = @max(row.x + row.w - text_x - 8.0 * s, 0.0);
            queueText(state, .{ .x = text_x, .y = row.y + 4.0 * s, .w = avail, .h = 16.0 * s }, truncatedText(state, .ui, font, avail, item.title), color(chrome.text), font, row);
            const rel = item.relative_path orelse item.subtitle;
            if (rel.len > 0) {
                queueText(state, .{ .x = text_x, .y = row.y + 20.0 * s, .w = avail, .h = 14.0 * s }, truncatedText(state, .ui, sub_font, avail, rel), color(chrome.text_muted), sub_font, row);
            }
        } else {
            const sub_max = @min(row.w * 0.42, 160.0 * s);
            const sub = truncatedText(state, .ui, sub_font, sub_max, item.subtitle);
            const sub_w = text_measure.textWidth(.ui, sub_font, sub);
            const sub_x = row.x + row.w - 10.0 * s - sub_w;
            const title_w = @max(sub_x - text_x - 8.0 * s, 0.0);
            queueText(state, .{ .x = text_x, .y = row.y + (row.h - font * 1.3) * 0.5, .w = title_w, .h = font * 1.3 }, truncatedText(state, .ui, font, title_w, item.title), color(if (item.online) chrome.text else chrome.text_muted), font, row);
            if (sub.len > 0) {
                queueText(state, .{ .x = sub_x, .y = row.y + (row.h - sub_font * 1.3) * 0.5, .w = sub_w + 1.0, .h = sub_font * 1.3 }, sub, color(chrome.text_muted), sub_font, row);
            }
        }
    }
}

// ---- conversation -----------------------------------------------------------

const WrappedText = struct {
    lines: [MAX_WRAP_LINES][]const u8 = @as([MAX_WRAP_LINES][]const u8, @splat("")),
    count: usize = 0,
    truncated: bool = false,
};

/// Measured greedy wrap. Lines are subslices of `text`; embedded newlines
/// force breaks and output is bounded to `max_lines`.
fn wrapText(text: []const u8, max_width: f32, role: palette.FontRole, font_size: f32, max_lines: usize) WrappedText {
    var wrapped: WrappedText = .{};
    const limit = @min(max_lines, MAX_WRAP_LINES);
    if (max_width <= 0.0 or limit == 0) return wrapped;
    var paragraphs = std.mem.splitScalar(u8, text, '\n');
    while (paragraphs.next()) |paragraph| {
        var remaining = std.mem.trimEnd(u8, paragraph, " \t\r");
        if (remaining.len == 0) {
            if (wrapped.count > 0 and wrapped.count < limit and wrapped.lines[wrapped.count - 1].len > 0) {
                wrapped.lines[wrapped.count] = "";
                wrapped.count += 1;
            }
            continue;
        }
        while (remaining.len > 0) {
            if (wrapped.count == limit) {
                wrapped.truncated = true;
                return wrapped;
            }
            const break_index = measuredLineBreak(remaining, max_width, role, font_size);
            wrapped.lines[wrapped.count] = std.mem.trimEnd(u8, remaining[0..break_index], " \t");
            wrapped.count += 1;
            remaining = std.mem.trimStart(u8, remaining[break_index..], " \t");
        }
    }
    while (wrapped.count > 0 and wrapped.lines[wrapped.count - 1].len == 0) wrapped.count -= 1;
    return wrapped;
}

fn measuredLineBreak(text: []const u8, max_width: f32, role: palette.FontRole, font_size: f32) usize {
    if (text_measure.textWidth(role, font_size, text) <= max_width) return text.len;
    var low: usize = 0;
    var high: usize = text.len - 1;
    var best: usize = 0;
    while (low <= high) {
        const mid = low + (high - low) / 2;
        const candidate = utf8FloorIndex(text, mid);
        if (text_measure.textWidth(role, font_size, text[0..candidate]) <= max_width) {
            best = @max(best, candidate);
            low = mid + 1;
        } else {
            if (mid == 0) break;
            high = mid - 1;
        }
    }
    if (best == 0) {
        var first: usize = 1;
        while (first < text.len and (text[first] & 0xC0) == 0x80) first += 1;
        return first;
    }
    if (std.mem.lastIndexOfScalar(u8, text[0..best], ' ')) |space_index| {
        if (space_index > 0) return space_index;
    }
    return best;
}

const ConversationalMentionSpan = struct {
    start: usize,
    end: usize,
    href: []const u8,
};

const ConversationalTextResult = struct {
    text: []const u8,
    mentions: [MAX_ITEM_MENTIONS]ConversationalMentionSpan = undefined,
    mention_count: usize = 0,
};

/// Light Markdown cleanup for conversational display: drops emphasis and
/// code ticks, heading hashes, and fence lines; turns list dashes into
/// bullets; converts canonical `@[Title](companion:...)` / `@[Title](chat:...)`
/// tokens into clean `@Title` spans with clickable hrefs.
fn conversationalText(state: *runtime.AppState, text: []const u8) []const u8 {
    return conversationalTextWithMentions(state, text).text;
}

fn conversationalTextWithMentions(state: *runtime.AppState, text: []const u8) ConversationalTextResult {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    const arena = state.palette_frame_text_arena.allocator();
    const buffer = arena.alloc(u8, trimmed.len * 2 + 16) catch return .{ .text = trimmed };
    var res: ConversationalTextResult = .{ .text = trimmed };
    var len: usize = 0;
    var lines = std.mem.splitScalar(u8, trimmed, '\n');
    var first = true;
    while (lines.next()) |raw_line| {
        const line = std.mem.trimEnd(u8, raw_line, " \t\r");
        if (std.mem.startsWith(u8, std.mem.trimStart(u8, line, " "), "```")) continue;
        if (!first) {
            buffer[len] = '\n';
            len += 1;
        }
        first = false;
        const leading = line.len - std.mem.trimStart(u8, line, " ").len;
        var body = line[leading..];
        while (body.len > 0 and body[0] == '#') body = body[1..];
        if (body.len != line[leading..].len) body = std.mem.trimStart(u8, body, " ");
        if ((std.mem.startsWith(u8, body, "- ") or std.mem.startsWith(u8, body, "* ")) and body.len > 2) {
            @memcpy(buffer[len..][0..leading], line[0..leading]);
            len += leading;
            const bullet = "• ";
            @memcpy(buffer[len..][0..bullet.len], bullet);
            len += bullet.len;
            body = body[2..];
        } else {
            @memcpy(buffer[len..][0..leading], line[0..leading]);
            len += leading;
        }
        var index: usize = 0;
        while (index < body.len) {
            if (body[index] == '@' and index + 1 < body.len and body[index + 1] == '[') {
                if (parseInlineMentionAt(arena, body, index)) |parsed| {
                    const span_start = len;
                    if (len + 1 + parsed.title.len <= buffer.len) {
                        buffer[len] = '@';
                        len += 1;
                        @memcpy(buffer[len..][0..parsed.title.len], parsed.title);
                        len += parsed.title.len;
                        if (res.mention_count < MAX_ITEM_MENTIONS) {
                            res.mentions[res.mention_count] = .{
                                .start = span_start,
                                .end = len,
                                .href = parsed.href,
                            };
                            res.mention_count += 1;
                        }
                    }
                    index = parsed.next_index;
                    continue;
                }
            }
            const byte = body[index];
            if (byte == '`') {
                index += 1;
                continue;
            }
            if ((byte == '*' or byte == '_') and index + 1 < body.len and body[index + 1] == byte) {
                index += 2;
                continue;
            }
            buffer[len] = byte;
            len += 1;
            index += 1;
        }
    }
    res.text = buffer[0..len];
    return res;
}

const InlineMentionParse = struct {
    title: []const u8,
    href: []const u8,
    next_index: usize,
};

fn parseInlineMentionAt(arena: std.mem.Allocator, body: []const u8, start: usize) ?InlineMentionParse {
    if (start + 5 >= body.len or body[start] != '@' or body[start + 1] != '[') return null;
    var j = start + 2;
    var close_bracket: ?usize = null;
    while (j < body.len) : (j += 1) {
        if (body[j] == '\\' and j + 1 < body.len) {
            j += 1;
            continue;
        }
        if (body[j] == ']') {
            close_bracket = j;
            break;
        }
    }
    const cb = close_bracket orelse return null;
    if (cb + 2 >= body.len or body[cb + 1] != '(') return null;
    const dest_start = cb + 2;
    var k = dest_start;
    var close_paren: ?usize = null;
    while (k < body.len) : (k += 1) {
        if (body[k] <= 0x20) break;
        if (body[k] == ')') {
            close_paren = k;
            break;
        }
    }
    const cp = close_paren orelse return null;
    const raw_label = body[start + 2 .. cb];
    const dest = body[dest_start..cp];
    const ref = (mentions.parseHrefAlloc(arena, dest, raw_label) catch return null) orelse return null;
    const href_copy = arena.dupe(u8, dest) catch return null;
    return .{
        .title = ref.title,
        .href = href_copy,
        .next_index = cp + 1,
    };
}

/// Wrap of one conversation body (prose at the transcript size), served
/// from the controller's cache when the same body was wrapped at the same
/// width, size and line cap with the same fonts. `cleaned` is the body's
/// `conversationalText` when the caller already has it.
fn bodyWrap(state: *runtime.AppState, body: []const u8, cleaned: ?[]const u8, max_width: f32, font_size: f32, max_lines: usize) controller.WrapCacheEntry {
    comptime std.debug.assert(MAX_WRAP_LINES <= controller.WRAP_CACHE_MAX_LINES);
    const key = wrapCacheKey(body, max_width, .prose, font_size, max_lines);
    if (state.companion_controller.wrapCacheGet(key)) |entry| return entry.*;
    const text = cleaned orelse conversationalText(state, body);
    const wrapped = wrapText(text, max_width, .prose, font_size, max_lines);
    var entry: controller.WrapCacheEntry = .{ .key = key, .count = @intCast(wrapped.count), .truncated = wrapped.truncated };
    var previous_end: usize = 0;
    for (wrapped.lines[0..wrapped.count], 0..) |line, index| {
        const start = sliceOffset(text, line) orelse previous_end;
        entry.starts[index] = @intCast(@min(start, std.math.maxInt(u16)));
        entry.ends[index] = @intCast(@min(start + line.len, std.math.maxInt(u16)));
        previous_end = start + line.len;
        entry.widest = @max(entry.widest, text_measure.textWidth(.prose, font_size, line));
    }
    state.companion_controller.wrapCachePut(entry);
    return entry;
}

fn wrapCacheKey(body: []const u8, max_width: f32, role: palette.FontRole, font_size: f32, max_lines: usize) u64 {
    var hasher = std.hash.Wyhash.init(0x7772_6170);
    hasher.update(body);
    hasher.update(std.mem.asBytes(&max_width));
    hasher.update(std.mem.asBytes(&font_size));
    hasher.update(&.{@as(u8, @intCast(@backingInt(role)))});
    hasher.update(std.mem.asBytes(&@as(u64, max_lines)));
    hasher.update(std.mem.asBytes(&text_measure.fontGeneration()));
    const key = hasher.final();
    return if (key == 0) 1 else key;
}

/// Rebuilds wrapped lines from cached offsets over the cleaned body text;
/// offsets are clamped so a cleaning fallback can never slice out of range.
fn cachedLines(entry: *const controller.WrapCacheEntry, text: []const u8) WrappedText {
    var wrapped: WrappedText = .{ .count = @min(entry.count, MAX_WRAP_LINES), .truncated = entry.truncated };
    for (0..wrapped.count) |index| {
        const end = @min(@as(usize, entry.ends[index]), text.len);
        const start = @min(@as(usize, entry.starts[index]), end);
        wrapped.lines[index] = text[start..end];
    }
    return wrapped;
}

const ConversationItemLayout = struct {
    height: f32,
};

fn bodyFont() f32 {
    return theme.scaledUi(TRANSCRIPT_FONT_CSS);
}

fn bodyLineHeight() f32 {
    return bodyFont() * TRANSCRIPT_LINE_HEIGHT_FACTOR;
}

fn conversationWidths(conversation: palette.Rect) struct { text: f32, bubble: f32 } {
    const s = companionScale();
    const text_w = @min(@max(conversation.w - CONTENT_INSET * 2.0 * s, 0.0), theme.scaledUi(READING_MAX_CSS));
    return .{ .text = text_w, .bubble = @max(text_w * 0.82 - 20.0 * s, 0.0) };
}

/// Left edge of the (possibly capped) reading column, centered in `area`.
fn columnX(area: palette.Rect) f32 {
    return area.x + @max((area.w - conversationWidths(area).text) * 0.5, 0.0);
}

/// Height of one conversation item; render and scroll extent share it.
fn conversationItemHeight(state: *runtime.AppState, item: *const controller.ActivityItem, conversation: palette.Rect) f32 {
    const s = companionScale();
    const widths = conversationWidths(conversation);
    return switch (item.kind) {
        .user => blk: {
            const wrapped = bodyWrap(state, item.body.slice(), null, widths.bubble, bodyFont(), USER_MAX_LINES);
            const label_h: f32 = if (voiceSpeaker(item) != null) VOICE_LABEL_H * s else 0.0;
            break :blk @as(f32, @floatFromInt(@max(wrapped.count, 1))) * bodyLineHeight() + 20.0 * s + 10.0 * s + label_h;
        },
        .assistant, .streaming => blk: {
            const wrapped = bodyWrap(state, item.body.slice(), null, widths.text, bodyFont(), ASSISTANT_MAX_LINES);
            if (wrapped.count == 0) break :blk 0.0;
            const label_h: f32 = if (voiceSpeaker(item) != null) VOICE_LABEL_H * s else 0.0;
            break :blk @as(f32, @floatFromInt(wrapped.count)) * bodyLineHeight() + 14.0 * s + label_h;
        },
        // R8: while the turn runs its tool rows fold under the live status.
        .tool, .process => if (!item.for_human and item.sequence >= PENDING_SEQUENCE and state.companion_controller.presentation.working and !state.companion_controller.live_details_open) 0.0 else TRACE_ROW_HEIGHT * s,
        // A skill it opened stays in view, folded tools or not.
        .skill, .exchange => SKILL_ROW_HEIGHT * s,
        .system => if (std.mem.trim(u8, item.body.slice(), " \t\r\n").len == 0) 0.0 else NOTE_ROW_HEIGHT * s,
    };
}

fn renderConversation(state: *runtime.AppState, geometry: Geometry) void {
    conversation_mention_hit_count = 0;
    const companion = &state.companion_controller;
    const frame = &companion.presentation;
    // R8: a running turn pins its compact status under the conversation.
    const status = liveStatusRect(state, geometry);
    if (status.w > 0.0) renderLiveStatus(state, status);
    var conversation = geometry.conversation;
    conversation.h = @max(conversation.h - status.h, 0.0);
    if (conversation.w <= 0.0 or conversation.h <= 0.0) return;
    if (frame.activity_count == 0) {
        renderEmptyState(state, geometry);
        if (chat_find.isOpenForCompanionSidecar()) {
            chat_find.renderBar(state, conversation, conversation);
        }
        return;
    }
    const s = companionScale();
    const pad = 10.0 * s;
    var total: f32 = pad * 2.0;
    for (frame.activity[0..frame.activity_count]) |*item| total += conversationItemHeight(state, item, conversation);
    const previous_scroll = companion.conversation_scroll_y;
    companion.updateConversationExtent(@max(total - conversation.h, 0.0));
    if (chat_find.isOpenForCompanionSidecar()) {
        if (chat_find.takeSidecarRevealItem()) |target_idx| {
            var item_top: f32 = pad;
            for (frame.activity[0..@min(target_idx, frame.activity_count)]) |*item| {
                item_top += conversationItemHeight(state, item, conversation);
            }
            const target_h = if (target_idx < frame.activity_count) conversationItemHeight(state, &frame.activity[target_idx], conversation) else 0.0;
            const margin = 52.0 * s;
            const desired = @max(if (target_h + margin * 2.0 < conversation.h) item_top - (conversation.h - target_h) * 0.5 else item_top - margin, 0.0);
            companion.conversation_scroll_y = std.math.clamp(desired, 0.0, companion.conversation_max_scroll);
            companion.conversation_follow_tail = false;
            companion.tail_gliding = false;
        }
    }
    // A streaming reply grows a line at a time; the followed tail glides
    // after it like a chat's instead of hopping (snaps under reduced motion).
    companion.easeConversationTail(previous_scroll, @intCast(@divTrunc(profiler.nowNs(), std.time.ns_per_ms)), conversation.h, frame.working and !state.app_config.reduced_motion.companion);
    var y = conversation.y + pad - companion.conversation_scroll_y;
    for (frame.activity[0..frame.activity_count], 0..) |*item, index| {
        const height = conversationItemHeight(state, item, conversation);
        if (height > 0.0 and y + height >= conversation.y and y <= conversation.y + conversation.h) {
            renderConversationItem(state, index, item, conversation, y);
        }
        y += height;
    }
    if (companion.conversation_scroll_y > 1.0) renderFade(state, conversation, true);
    if (companion.conversation_max_scroll - companion.conversation_scroll_y > 1.0 and !companion.tail_gliding) renderFade(state, conversation, false);
    if (chat_find.isOpenForCompanionSidecar()) {
        chat_find.renderBar(state, conversation, conversation);
    }
}

/// The compact live status row (R8): at the conversation's bottom while the
/// companion's turn runs; empty otherwise.
fn liveStatusRect(state: *const runtime.AppState, geometry: Geometry) palette.Rect {
    const companion = &state.companion_controller;
    if (!companion.presentation.working or companion.view != .conversation) return .{};
    const conversation = geometry.conversation;
    const h = LIVE_STATUS_H * companionScale();
    if (conversation.w <= 0.0 or conversation.h < h * 3.0) return .{};
    return .{ .x = conversation.x + 10.0 * companionScale(), .y = conversation.y + conversation.h - h, .w = conversation.w - 20.0 * companionScale(), .h = h };
}

pub const LiveLabel = enum {
    working,
    thinking,
    needs_you,

    pub fn text(self: LiveLabel) []const u8 {
        return switch (self) {
            .working => "Working…",
            .thinking => "Thinking…",
            .needs_you => "Needs you",
        };
    }
};

/// "Needs you" while an approval waits, "Working…" while a tool runs,
/// else "Thinking…".
pub fn liveLabel(frame: *const controller.Frame) LiveLabel {
    if (frame.has_approval) return .needs_you;
    for (frame.activity[0..frame.activity_count]) |*item| {
        if (item.sequence < PENDING_SEQUENCE or (item.kind != .tool and item.kind != .process)) continue;
        const status = item.status orelse continue;
        if (status == .pending or status == .in_progress) return .working;
    }
    return .thinking;
}

fn pendingToolCount(frame: *const controller.Frame) usize {
    var count: usize = 0;
    for (frame.activity[0..frame.activity_count]) |*item| {
        if (!item.for_human and item.sequence >= PENDING_SEQUENCE and (item.kind == .tool or item.kind == .process)) count += 1;
    }
    return count;
}

// Compact live status: the animated avatar, the label, and a details toggle.
fn renderLiveStatus(state: *runtime.AppState, rect: palette.Rect) void {
    const s = companionScale();
    const chrome = theme.companionChrome();
    const companion = &state.companion_controller;
    const label = liveLabel(&companion.presentation);
    const hovered = headerButtonHovered(state, rect);
    const tone = if (label == .needs_you) chrome.warning else chrome.accent;
    queuePanel(state, rect, color(opaqueOver(surface(), theme.withAlpha(tone, if (hovered) 30 else 18))), color(opaqueOver(surface(), theme.withAlpha(tone, 90))), rect.h * 0.5, 1.0 * s);
    const avatar = rect.h - 8.0 * s;
    drawAvatar(state, .{ .x = rect.x + 6.0 * s, .y = rect.y + 4.0 * s, .w = avatar, .h = avatar }, companion.visualState(), companion.identity.appearance);
    const text_x = rect.x + 12.0 * s + avatar;
    queueBoldText(state, .{ .x = text_x, .y = rect.y + (rect.h - 17.0 * s) * 0.5, .w = rect.w * 0.5, .h = 17.0 * s }, label.text(), color(if (label == .needs_you) chrome.warning else chrome.text), 12.5 * s, rect);
    const tools = pendingToolCount(&companion.presentation);
    if (tools > 0) {
        const detail = framePrint(state, "{d} tool{s} · {s}", .{ tools, if (tools == 1) "" else "s", if (companion.live_details_open) "Hide" else "Show" });
        const w = text_measure.textWidth(.ui, 11.5 * s, detail);
        queueText(state, .{ .x = rect.x + rect.w - w - 14.0 * s, .y = rect.y + (rect.h - 16.0 * s) * 0.5, .w = w + 1.0, .h = 16.0 * s }, detail, color(chrome.text_muted), 11.5 * s, rect);
    }
}

fn renderFade(state: *runtime.AppState, conversation: palette.Rect, top: bool) void {
    const s = companionScale();
    const h = 14.0 * s;
    const steps = 4;
    for (0..steps) |step| {
        const t = @as(f32, @floatFromInt(step)) / @as(f32, @floatFromInt(steps));
        const strip_h = h / @as(f32, @floatFromInt(steps));
        const y = if (top) conversation.y + strip_h * @as(f32, @floatFromInt(step)) else conversation.y + conversation.h - strip_h * @as(f32, @floatFromInt(step + 1));
        const alpha: u8 = @intFromFloat((1.0 - t) * 200.0);
        queueRect(state, .{ .x = conversation.x + 2.0 * s, .y = y, .w = @max(conversation.w - 4.0 * s, 0.0), .h = strip_h }, color(theme.withAlpha(surface(), alpha)));
    }
}

/// "🧩 Using skill: X", like the transcript's chips in the panel's type size.
fn skillChip(state: *runtime.AppState, item: *const controller.ActivityItem, conversation: palette.Rect, y: f32) struct { rect: palette.Rect, label: skill_use_chips.Label } {
    const s = companionScale();
    const w = conversationWidths(conversation).text;
    const pad = 24.0 * s;
    const label = skill_use_chips.fitLabelFont(state, item.author.slice(), w - pad, SKILL_FONT * s);
    const chip_w = @min(text_measure.textWidth(.ui, SKILL_FONT * s, label.text) + pad, w);
    return .{ .label = label, .rect = .{ .x = @round(columnX(conversation)), .y = @round(y + 2.0 * s), .w = @round(chip_w), .h = @round((SKILL_ROW_HEIGHT - 6.0) * s) } };
}

fn renderSkillChip(state: *runtime.AppState, item: *const controller.ActivityItem, conversation: palette.Rect, y: f32) void {
    const s = companionScale();
    const chrome = theme.companionChrome();
    const chip = skillChip(state, item, conversation, y);
    const over = if (intersectRect(chip.rect, conversation)) |visible| headerButtonHovered(state, visible) else false;
    const lit = over and skillTarget(state, item).clickable();
    queuePanelClipped(state, chip.rect, color(opaqueOver(surface(), theme.withAlpha(chrome.accent, if (lit) 41 else 26))), color(opaqueOver(surface(), theme.withAlpha(chrome.accent, 76))), chip.rect.h * 0.5, 1.0 * s, conversation);
    const line_h = SKILL_FONT * 1.4 * s;
    queueText(state, .{ .x = chip.rect.x + 12.0 * s, .y = chip.rect.y + (chip.rect.h - line_h) * 0.5, .w = chip.rect.w - 16.0 * s, .h = line_h }, chip.label.text, color(if (lit) chrome.text else chrome.text_muted), SKILL_FONT * s, conversation);
    if (over and chip.label.cut) tooltip.queue(state, chip.rect, framePrint(state, "{s}", .{item.author.slice()}));
}

/// What the chip of one activity item opens, on the device its chat runs on.
fn skillTarget(state: *runtime.AppState, item: *const controller.ActivityItem) skill_uses.Target {
    const presentation = &state.companion_controller.presentation;
    const remote = if (state.companion_roster.activeConst()) |entry| entry.is_remote else false;
    const chat = &state.remote_companion_sync.active_remote_chat;
    return .{
        .profile_id = if (remote) chat.host_id.slice() else chat_types.LOCAL_RUNTIME_PROFILE_ID,
        .workspace_id = if (remote) chat.workspace_id.slice() else presentation.workspace_id.slice(),
        .thread_id = presentation.thread_id.slice(),
        .tool_call_id = item.skill.tool_call_id.slice(),
        .name = item.author.slice(),
        .companion_id = item.skill.companion_id.slice(),
        .open = item.skill.open,
    };
}

fn openSkillItem(state: *runtime.AppState, index: usize) void {
    const presentation = &state.companion_controller.presentation;
    if (index >= presentation.activity_count) return;
    const item = &presentation.activity[index];
    if (item.kind != .skill) return;
    // Opening replaces the presentation these strings live in.
    const target = skillTarget(state, item).dupe(state.palette_frame_text_arena.allocator()) catch return;
    skill_use_chips.open(state, target);
}

/// "▸ Juniper → Connections crew · 14:05": a companion's exchange with another
/// chat, folded into one line like the crew notes of a chat pane.
fn exchangeRow(conversation: palette.Rect, y: f32) palette.Rect {
    const s = companionScale();
    return .{ .x = @round(columnX(conversation)), .y = @round(y + 2.0 * s), .w = @round(conversationWidths(conversation).text), .h = @round((SKILL_ROW_HEIGHT - 6.0) * s) };
}

fn renderExchangeItem(state: *runtime.AppState, item: *const controller.ActivityItem, conversation: palette.Rect, y: f32) void {
    const s = companionScale();
    const chrome = theme.companionChrome();
    const row = exchangeRow(conversation, y);
    const over = if (intersectRect(row, conversation)) |visible| headerButtonHovered(state, visible) else false;
    if (over) queuePanelClipped(state, row, color(opaqueOver(surface(), chrome.ready_fill)), color(hairline()), 7.0 * s, 1.0 * s, conversation);
    const font = SKILL_FONT * s;
    const line_h = font * 1.4;
    const text_y = row.y + (row.h - line_h) * 0.5;
    const ink = color(if (over) chrome.text else chrome.text_muted);
    const label_x = row.x + 18.0 * s;
    queueText(state, .{ .x = row.x + 4.0 * s, .y = text_y, .w = 14.0 * s, .h = line_h }, if (crew_exchange.isOpen(state, item.exchange)) "▾" else "▸", ink, font, conversation);
    const time = item.body.slice();
    const time_w = if (time.len > 0) text_measure.textWidth(.ui, font, time) + 10.0 * s else 0.0;
    const label = truncatedText(state, .ui, font, @max(row.w - 22.0 * s - time_w, 0.0), item.author.slice());
    const label_w = text_measure.textWidth(.ui, font, label);
    queueText(state, .{ .x = label_x, .y = text_y, .w = label_w + 1.0, .h = line_h }, label, ink, font, conversation);
    if (time.len > 0) queueText(state, .{ .x = label_x + label_w + 10.0 * s, .y = text_y, .w = time_w, .h = line_h }, time, color(chrome.text_subtle), font, conversation);
    if (over and label.len < item.author.slice().len) tooltip.queue(state, row, framePrint(state, "{s}", .{item.author.slice()}));
}

/// Opens or folds an exchange where it stands: the line under the pointer
/// stays put, and text selected by item no longer matches.
fn toggleExchangeItem(state: *runtime.AppState, index: usize) void {
    const companion = &state.companion_controller;
    if (index >= companion.presentation.activity_count) return;
    const item = &companion.presentation.activity[index];
    if (item.kind != .exchange) return;
    companion.clearTextSelection();
    companion.conversation_follow_tail = false;
    companion.tail_gliding = false;
    // The next extent update must not read "at the end" as "follow it".
    companion.conversation_max_scroll = std.math.floatMax(f32);
    crew_exchange.toggle(state, item.exchange);
    state.companion_remote_frame_revision = 0;
}

/// Click targets and keyboard stops of the chips and exchange lines in view.
fn registerSkillHits(state: *runtime.AppState, geometry: Geometry) void {
    const companion = &state.companion_controller;
    if (companion.view != .conversation) return;
    var conversation = geometry.conversation;
    conversation.h = @max(conversation.h - liveStatusRect(state, geometry).h, 0.0);
    if (conversation.w <= 0.0 or conversation.h <= 0.0) return;
    var y = conversationItemTop(state, conversation, 0);
    for (companion.presentation.activity[0..companion.presentation.activity_count], 0..) |*item, index| {
        const height = conversationItemHeight(state, item, conversation);
        defer y += height;
        if (item.kind == .exchange) {
            if (intersectRect(exchangeRow(conversation, y), conversation)) |visible| addTabHit(companion, visible, .exchange, index);
            continue;
        }
        if (item.kind != .skill or !skillTarget(state, item).clickable()) continue;
        const visible = intersectRect(skillChip(state, item, conversation, y).rect, conversation) orelse continue;
        addTabHit(companion, visible, .skill_use, index);
    }
}

fn renderConversationItem(state: *runtime.AppState, item_index: usize, item: *const controller.ActivityItem, conversation: palette.Rect, y: f32) void {
    if (item.kind == .skill) return renderSkillChip(state, item, conversation, y);
    if (item.kind == .exchange) return renderExchangeItem(state, item, conversation, y);
    const s = companionScale();
    const chrome = theme.companionChrome();
    const layout = itemTextLayout(state, item, conversation, y);
    if (layout.bubble) |bubble| {
        queuePanelClipped(state, bubble, color(opaqueOver(surface(), chrome.ready_fill)), color(opaqueOver(surface(), theme.withAlpha(chrome.accent, 60))), 12.0 * s, 1.0 * s, conversation);
    }
    renderFindHighlights(state, item_index, &layout, conversation);
    renderTextSelection(state, item_index, &layout, conversation);
    if (layout.voice_label) |label| renderVoiceLabel(state, label.x, label.y, label.label, item.kind == .user, conversation);
    if (layout.live_note_icon) |icon| queueWaveform(state, icon, color(chrome.text_subtle), conversation);
    const text_color = switch (item.kind) {
        .user, .assistant, .streaming => chrome.text,
        .tool, .process, .system, .skill, .exchange => chrome.text_muted,
    };
    if (item.kind == .tool or item.kind == .process) {
        const status = item.status orelse .completed;
        const glyph: []const u8 = switch (status) {
            .pending, .in_progress => "●",
            .completed => "✓",
            .failed => "✕",
            .cancelled => "–",
        };
        const glyph_color = switch (status) {
            .pending, .in_progress => chrome.accent,
            .completed => chrome.text_subtle,
            .failed => chrome.danger,
            .cancelled => chrome.text_subtle,
        };
        queueText(state, .{ .x = columnX(conversation) + 2.0 * s, .y = y + 4.0 * s, .w = 14.0 * s, .h = TRACE_LINE_HEIGHT * s }, glyph, color(glyph_color), TRACE_FONT * s, conversation);
    }
    for (layout.lines[0..layout.count], 0..) |line, index| {
        const last = index + 1 == layout.count;
        const suffix: []const u8 = if (last and item.kind == .streaming) " ▍" else if (last and layout.truncated) " …" else "";
        if (layout.mention_count == 0) {
            const shown = if (suffix.len > 0) framePrint(state, "{s}{s}", .{ line.text, suffix }) else line.text;
            const rect: palette.Rect = .{ .x = line.x, .y = line.y, .w = line.w, .h = line.h };
            state.palette_overlay_batch.roleText(state.allocator, nonNegativeRect(rect), shown, color(text_color), line.font, line.role, null, nonNegativeRect(conversation)) catch |err| log.warn("failed to queue text: {s}", .{@errorName(err)});
            continue;
        }
        renderLineWithMentions(state, line, suffix, layout.mentions[0..layout.mention_count], color(text_color), color(chrome.accent), conversation, s);
    }
}

fn renderLineWithMentions(
    state: *runtime.AppState,
    line: SelectableLine,
    suffix: []const u8,
    spans: []const ConversationalMentionSpan,
    normal_color: palette.Color,
    link_color: palette.Color,
    clip: palette.Rect,
    s: f32,
) void {
    const line_start = line.offset;
    const line_end = line.offset + line.text.len;
    var cursor: usize = 0;
    for (spans) |span| {
        if (span.end <= line_start or span.start >= line_end) continue;
        const seg_start = @max(span.start, line_start) - line_start;
        const seg_end = @min(span.end, line_end) - line_start;
        if (seg_start > cursor) {
            const plain = line.text[cursor..seg_start];
            const px = line.x + text_measure.textPrefixWidth(line.role, line.text, line.font, cursor);
            const pw = text_measure.textWidth(line.role, line.font, plain) + 2.0;
            state.palette_overlay_batch.roleText(state.allocator, nonNegativeRect(.{ .x = px, .y = line.y, .w = pw, .h = line.h }), plain, normal_color, line.font, line.role, null, nonNegativeRect(clip)) catch {};
        }
        const mention_seg = line.text[seg_start..seg_end];
        const mx = line.x + text_measure.textPrefixWidth(line.role, line.text, line.font, seg_start);
        const mw = text_measure.textWidth(line.role, line.font, mention_seg);
        const mrect: palette.Rect = .{ .x = mx, .y = line.y, .w = mw + 2.0, .h = line.h };
        state.palette_overlay_batch.roleText(state.allocator, nonNegativeRect(mrect), mention_seg, link_color, line.font, line.role, null, nonNegativeRect(clip)) catch {};
        const ul_h = @max(@round(1.0 * s), 1.0);
        const ul_y = @round(line.y + line.h - 2.0 * s);
        queueRoundedRectClipped(state, .{ .x = @round(mx), .y = ul_y, .w = @max(@round(mw), 1.0), .h = ul_h }, link_color, 0.0, clip);
        if (intersectRect(mrect, clip)) |hit_rect| {
            recordConversationMentionHit(hit_rect, span.href);
        }
        cursor = seg_end;
    }
    if (cursor < line.text.len or suffix.len > 0) {
        const tail = line.text[cursor..];
        const shown = if (suffix.len > 0) framePrint(state, "{s}{s}", .{ tail, suffix }) else tail;
        const tx = line.x + text_measure.textPrefixWidth(line.role, line.text, line.font, cursor);
        const tw = @max(line.x + line.w - tx, text_measure.textWidth(line.role, line.font, shown) + 2.0);
        state.palette_overlay_batch.roleText(state.allocator, nonNegativeRect(.{ .x = tx, .y = line.y, .w = tw, .h = line.h }), shown, normal_color, line.font, line.role, null, nonNegativeRect(clip)) catch {};
    }
}

fn intersectRect(a: palette.Rect, b: palette.Rect) ?palette.Rect {
    const x1 = @max(a.x, b.x);
    const y1 = @max(a.y, b.y);
    const x2 = @min(a.x + a.w, b.x + b.w);
    const y2 = @min(a.y + a.h, b.y + b.h);
    if (x2 <= x1 or y2 <= y1) return null;
    return .{ .x = x1, .y = y1, .w = x2 - x1, .h = y2 - y1 };
}

// ---- selectable conversation text --------------------------------------------

/// One drawn line of an activity item, positioned, with its byte offset into
/// the item's displayed text. Rendering, hit-testing, highlighting and copy
/// all read this one layout so they cannot drift apart.
const SelectableLine = struct {
    x: f32,
    y: f32,
    w: f32,
    h: f32,
    text: []const u8,
    offset: usize,
    role: palette.FontRole,
    font: f32,
};

const ItemTextLayout = struct {
    /// Everything the item displays; selection offsets index into this.
    text: []const u8 = "",
    lines: [MAX_WRAP_LINES]SelectableLine = undefined,
    count: usize = 0,
    truncated: bool = false,
    bubble: ?palette.Rect = null,
    /// Where the "<speaker> · voice" label (or a Live note's waveform) goes.
    voice_label: ?struct { x: f32, y: f32, label: RowLabel } = null,
    live_note_icon: ?palette.Rect = null,
    mentions: [MAX_ITEM_MENTIONS]ConversationalMentionSpan = undefined,
    mention_count: usize = 0,
};

fn itemTextLayout(state: *runtime.AppState, item: *const controller.ActivityItem, conversation: palette.Rect, y: f32) ItemTextLayout {
    const s = companionScale();
    const widths = conversationWidths(conversation);
    const x = columnX(conversation);
    const line_h = bodyLineHeight();
    const font = bodyFont();
    var layout: ItemTextLayout = .{};
    switch (item.kind) {
        .user, .assistant, .streaming => {
            const user = item.kind == .user;
            const parsed_text = conversationalTextWithMentions(state, item.body.slice());
            layout.text = parsed_text.text;
            layout.mentions = parsed_text.mentions;
            layout.mention_count = parsed_text.mention_count;
            const wrap = bodyWrap(state, item.body.slice(), layout.text, if (user) widths.bubble else widths.text, font, if (user) USER_MAX_LINES else ASSISTANT_MAX_LINES);
            const wrapped = cachedLines(&wrap, layout.text);
            layout.truncated = wrapped.truncated;
            var origin_x = x;
            var origin_y = y + 6.0 * s;
            var line_w = widths.text + 12.0 * s;
            const speaker = voiceSpeaker(item);
            const label_h: f32 = if (speaker != null) VOICE_LABEL_H * s else 0.0;
            if (user) {
                var widest: f32 = wrap.widest;
                if (speaker) |who| widest = @max(widest, voiceLabelWidth(state, who));
                const bubble_w = @min(widest + 22.0 * s, widths.bubble + 20.0 * s);
                const bubble_h = @as(f32, @floatFromInt(@max(wrapped.count, 1))) * line_h + 18.0 * s + label_h;
                const bubble: palette.Rect = .{ .x = x + widths.text - bubble_w, .y = y + 4.0 * s, .w = bubble_w, .h = bubble_h };
                layout.bubble = bubble;
                origin_x = bubble.x + 11.0 * s;
                origin_y = bubble.y + 9.0 * s;
                line_w = widths.bubble + 4.0 * s;
                // Voice labels sit right-aligned on the bubble's first row.
                if (speaker) |who| layout.voice_label = .{ .x = bubble.x + bubble.w - 11.0 * s - voiceLabelWidth(state, who), .y = origin_y - 2.0 * s, .label = who };
            } else if (speaker) |who| {
                layout.voice_label = .{ .x = origin_x, .y = origin_y - 2.0 * s, .label = who };
            }
            origin_y += label_h;
            var previous_end: usize = 0;
            for (wrapped.lines[0..wrapped.count], 0..) |line, index| {
                const offset = sliceOffset(layout.text, line) orelse previous_end;
                previous_end = offset + line.len;
                layout.lines[index] = .{ .x = origin_x, .y = origin_y + @as(f32, @floatFromInt(index)) * line_h, .w = line_w, .h = line_h, .text = line, .offset = offset, .role = .prose, .font = font };
            }
            layout.count = wrapped.count;
        },
        .tool, .process => {
            const label = if (item.body.slice().len > 0)
                framePrint(state, "{s} · {s}", .{ item.author.slice(), singleLineText(state, item.body.slice()) })
            else
                item.author.slice();
            const text_w = @max(widths.text - 20.0 * s, 0.0);
            layout.text = truncatedText(state, .mono, TRACE_FONT * s, text_w, label);
            layout.lines[0] = .{ .x = x + 18.0 * s, .y = y + 4.0 * s, .w = text_w, .h = TRACE_LINE_HEIGHT * s, .text = layout.text, .offset = 0, .role = .mono, .font = TRACE_FONT * s };
            layout.count = 1;
        },
        // Buttons, not selectable text.
        .skill, .exchange => {},
        .system => {
            if (std.mem.trim(u8, item.body.slice(), " \t\r\n").len == 0) return layout;
            // Live notes lead with the waveform, like the phones' VoiceNote.
            const indent: f32 = if (isLiveNote(item)) 16.0 * s else 0.0;
            if (indent > 0.0) layout.live_note_icon = .{ .x = x, .y = y + 3.0 * s + (TRACE_LINE_HEIGHT * s - 11.0 * s) * 0.5, .w = 11.0 * s, .h = 11.0 * s };
            const text_w = @max(widths.text - indent, 0.0);
            layout.text = truncatedText(state, .ui, NOTE_FONT * s, text_w, singleLineText(state, item.body.slice()));
            layout.lines[0] = .{ .x = x + indent, .y = y + 3.0 * s, .w = text_w, .h = TRACE_LINE_HEIGHT * s, .text = layout.text, .offset = 0, .role = .ui, .font = NOTE_FONT * s };
            layout.count = 1;
        },
    }
    return layout;
}

/// Byte offset of `part` inside `whole` when it is a sub-slice of it.
fn sliceOffset(whole: []const u8, part: []const u8) ?usize {
    if (part.len == 0) return null;
    const base = @intFromPtr(whole.ptr);
    const at = @intFromPtr(part.ptr);
    if (at < base or at + part.len > base + whole.len) return null;
    return at - base;
}

/// Top y of every activity item, matching `renderConversation`.
fn conversationItemTop(state: *runtime.AppState, conversation: palette.Rect, target: usize) f32 {
    const companion = &state.companion_controller;
    var y = conversation.y + 10.0 * companionScale() - companion.conversation_scroll_y;
    for (companion.presentation.activity[0..@min(target, companion.presentation.activity_count)]) |*item| y += conversationItemHeight(state, item, conversation);
    return y;
}

/// Byte index in `line` nearest to x (snapped to a UTF-8 boundary).
fn lineByteAtX(line: SelectableLine, x: f32) usize {
    if (x <= line.x) return 0;
    var previous_boundary: usize = 0;
    var previous_w: f32 = 0.0;
    var index: usize = 0;
    while (index < line.text.len) {
        const step = std.unicode.utf8ByteSequenceLength(line.text[index]) catch 1;
        index = @min(index + step, line.text.len);
        const w = text_measure.textPrefixWidth(line.role, line.text, line.font, index);
        if (line.x + (previous_w + w) * 0.5 >= x) return previous_boundary;
        previous_boundary = index;
        previous_w = w;
    }
    return line.text.len;
}

/// Caret position under a pointer, clamped into the conversation's items.
fn conversationPointAt(state: *runtime.AppState, conversation: palette.Rect, x: f32, y: f32) ?controller.TextPoint {
    const companion = &state.companion_controller;
    const count = companion.presentation.activity_count;
    if (count == 0) return null;
    var top = conversationItemTop(state, conversation, 0);
    if (y < top) return .{ .item = 0, .offset = 0 };
    var last_text: ?controller.TextPoint = null;
    for (companion.presentation.activity[0..count], 0..) |*item, index| {
        const height = conversationItemHeight(state, item, conversation);
        defer top += height;
        if (height <= 0.0) continue;
        const layout = itemTextLayout(state, item, conversation, top);
        if (layout.count == 0) continue;
        last_text = .{ .item = index, .offset = layout.text.len };
        if (y >= top + height) continue;
        var line = layout.lines[layout.count - 1];
        for (layout.lines[0..layout.count]) |candidate| {
            if (y < candidate.y + candidate.h) {
                line = candidate;
                break;
            }
        }
        return .{ .item = index, .offset = @min(line.offset + lineByteAtX(line, x), layout.text.len) };
    }
    return last_text;
}

/// Selectable blocks of the visible text surface: conversation items, or
/// the expanded schedule's name, prompt, and last error.
fn textBlockCount(state: *runtime.AppState) usize {
    const companion = &state.companion_controller;
    if (companion.view == .schedules) return expandedScheduleBlocks(state).count;
    return companion.presentation.activity_count;
}

/// Text an item displays (what selection offsets index into).
fn itemSelectableText(state: *runtime.AppState, index: usize, conversation: palette.Rect) []const u8 {
    const companion = &state.companion_controller;
    if (companion.view == .schedules) {
        const blocks = expandedScheduleBlocks(state);
        return if (index < blocks.count) blocks.texts[index] else "";
    }
    if (index >= companion.presentation.activity_count) return "";
    return itemTextLayout(state, &companion.presentation.activity[index], conversation, 0.0).text;
}

fn isWordByte(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '_' or byte == '-' or byte >= 0x80;
}

fn selectWordAt(state: *runtime.AppState, conversation: palette.Rect, point: controller.TextPoint) void {
    const text = itemSelectableText(state, point.item, conversation);
    var start = @min(point.offset, text.len);
    var end = start;
    while (start > 0 and isWordByte(text[start - 1])) start -= 1;
    while (end < text.len and isWordByte(text[end])) end += 1;
    if (start == end and end < text.len) end = utf8FloorIndex(text, end + 1);
    state.companion_controller.selectTextRange(.{ .item = point.item, .offset = start }, .{ .item = point.item, .offset = end });
}

fn selectItemAt(state: *runtime.AppState, conversation: palette.Rect, item: usize) void {
    const text = itemSelectableText(state, item, conversation);
    state.companion_controller.selectTextRange(.{ .item = item, .offset = 0 }, .{ .item = item, .offset = text.len });
}

fn selectAllConversation(state: *runtime.AppState, conversation: palette.Rect) void {
    const count = textBlockCount(state);
    if (count == 0) return;
    const text = itemSelectableText(state, count - 1, conversation);
    state.companion_controller.selectTextRange(.{ .item = 0, .offset = 0 }, .{ .item = count - 1, .offset = text.len });
}

/// Selected conversation text, items separated by a blank line. Caller frees.
fn selectedTextAlloc(state: *runtime.AppState, allocator: std.mem.Allocator, conversation: palette.Rect) !?[]u8 {
    const range = state.companion_controller.textRange() orelse return null;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var item = range.start.item;
    while (item <= range.end.item and item < textBlockCount(state)) : (item += 1) {
        const text = itemSelectableText(state, item, conversation);
        const from = if (item == range.start.item) @min(range.start.offset, text.len) else 0;
        const to = if (item == range.end.item) @min(range.end.offset, text.len) else text.len;
        if (to <= from) continue;
        if (out.items.len > 0) try out.appendSlice(allocator, "\n\n");
        try out.appendSlice(allocator, text[from..to]);
    }
    if (out.items.len == 0) {
        out.deinit(allocator);
        return null;
    }
    return try out.toOwnedSlice(allocator);
}

fn copyConversationSelection(state: *runtime.AppState) void {
    const companion = &state.companion_controller;
    const geometry = computeGeometry(state, companion.frame_width, companion.frame_height);
    const text = (selectedTextAlloc(state, state.allocator, geometry.conversation) catch {
        state.setSidebarNotice("Failed to copy selection.");
        return;
    }) orelse return;
    defer state.allocator.free(text);
    if (state.setClipboardText(text)) state.setSidebarNotice("Copied selection.") else state.setSidebarNotice("Failed to copy selection.");
}

/// Highlights the selected part of each line of one item.
fn renderFindHighlights(state: *runtime.AppState, item_index: usize, layout: *const ItemTextLayout, conversation: palette.Rect) void {
    const hl = chat_find.companionItemHighlight(item_index) orelse return;
    const frame = &state.companion_controller.presentation;
    const scan_text = if (item_index < frame.activity_count and
        (frame.activity[item_index].kind == .assistant or frame.activity[item_index].kind == .streaming))
        quiet_markers.stripAssistantQuietMarker(layout.text, frame.activity[item_index].kind == .streaming)
    else
        layout.text;
    if (hl.query.len == 0 or scan_text.len < hl.query.len) return;
    const passive_fill = color(theme.withAlpha(theme.warning(), if (theme.isLightPalette()) 84 else 68));
    const active_fill = color(theme.withAlpha(theme.warning(), if (theme.isLightPalette()) 185 else 170));
    var occ: usize = 0;
    var pos: usize = 0;
    while (pos + hl.query.len <= scan_text.len and occ < 64) {
        const found = if (hl.case_sensitive)
            std.mem.find(u8, scan_text[pos..], hl.query)
        else
            std.ascii.findIgnoreCase(scan_text[pos..], hl.query);
        const rel = found orelse break;
        const from = pos + rel;
        const to = from + hl.query.len;
        const fill = if (hl.active_occurrence != null and hl.active_occurrence.? == occ) active_fill else passive_fill;
        occ += 1;
        for (layout.lines[0..layout.count]) |line| {
            const line_end = line.offset + line.text.len;
            if (to <= line.offset or from >= line_end) continue;
            const a = @max(from, line.offset) - line.offset;
            const b = @min(to, line_end) - line.offset;
            const x0 = line.x + text_measure.textPrefixWidth(line.role, line.text, line.font, a);
            const x1 = line.x + text_measure.textPrefixWidth(line.role, line.text, line.font, b);
            if (x1 > x0) {
                queueRoundedRectClipped(state, .{ .x = x0, .y = line.y, .w = x1 - x0, .h = line.h }, fill, 2.0 * companionScale(), conversation);
            }
        }
        pos = to;
    }
}

fn renderTextSelection(state: *runtime.AppState, item_index: usize, layout: *const ItemTextLayout, conversation: palette.Rect) void {
    const range = state.companion_controller.textRange() orelse return;
    if (item_index < range.start.item or item_index > range.end.item) return;
    const from = if (item_index == range.start.item) range.start.offset else 0;
    const to = if (item_index == range.end.item) range.end.offset else layout.text.len;
    const fill = color(theme.withAlpha(theme.selection(), 90));
    for (layout.lines[0..layout.count], 0..) |line, index| {
        const line_end = line.offset + line.text.len;
        // A selection running past this line also covers its line break.
        const spans_break = to > line_end and index + 1 < layout.count;
        if (to <= line.offset or from > line_end or (from == line_end and !spans_break)) continue;
        const a = @max(from, line.offset) - line.offset;
        const b = @min(to, line_end) - line.offset;
        const x0 = line.x + text_measure.textPrefixWidth(line.role, line.text, line.font, a);
        var x1 = line.x + text_measure.textPrefixWidth(line.role, line.text, line.font, b);
        if (spans_break) x1 += line.font * 0.35;
        if (x1 <= x0) continue;
        queueRoundedRectClipped(state, .{ .x = x0, .y = line.y, .w = x1 - x0, .h = line.h }, fill, 2.0 * companionScale(), conversation);
    }
}

// ---- conversation text menu -----------------------------------------------------

const TEXT_MENU_ROWS = [_]struct { label: []const u8, action: controller.HitAction }{
    .{ .label = "Copy", .action = .text_copy },
    .{ .label = "Select all", .action = .text_select_all },
};

const TextMenuLayout = struct { menu: palette.Rect, rows: [TEXT_MENU_ROWS.len]palette.Rect };

fn textMenuLayout(state: *runtime.AppState, geometry: Geometry) TextMenuLayout {
    const companion = &state.companion_controller;
    const pad = theme.scaledUi(context_menu.PAD_UI);
    const row_h = theme.scaledUi(context_menu.ROW_HEIGHT_UI);
    const w = theme.scaledUi(150.0);
    const h = pad * 2.0 + row_h * @as(f32, @floatFromInt(TEXT_MENU_ROWS.len));
    const x = std.math.clamp(companion.text_menu_x, geometry.window.x, @max(geometry.window.x + geometry.window.w - w, geometry.window.x));
    const y = std.math.clamp(companion.text_menu_y, geometry.window.y, @max(geometry.window.y + geometry.window.h - h, geometry.window.y));
    var layout: TextMenuLayout = .{ .menu = .{ .x = x, .y = y, .w = w, .h = h }, .rows = undefined };
    for (&layout.rows, 0..) |*row, index| row.* = .{ .x = x + pad, .y = y + pad + row_h * @as(f32, @floatFromInt(index)), .w = w - pad * 2.0, .h = row_h };
    return layout;
}

fn registerTextMenuHits(state: *runtime.AppState, geometry: Geometry) void {
    const companion = &state.companion_controller;
    const layout = textMenuLayout(state, geometry);
    companion.addHit(geometry.window, .menu_dismiss);
    companion.addHit(layout.menu, .body);
    const has_selection = companion.textRange() != null;
    for (TEXT_MENU_ROWS, layout.rows) |row, rect| {
        if (row.action == .text_copy and !has_selection) continue;
        companion.addHit(rect, row.action);
    }
}

fn renderTextMenu(state: *runtime.AppState, geometry: Geometry) void {
    const layout = textMenuLayout(state, geometry);
    const panel = context_menu.queuePanel(state, layout.menu);
    const has_selection = state.companion_controller.textRange() != null;
    for (TEXT_MENU_ROWS, layout.rows) |row, rect| {
        const enabled = row.action != .text_copy or has_selection;
        context_menu.queueLabel(state, rect, row.label, context_menu.labelColor(enabled, false), 0.0, 0.0, panel);
    }
}

const EmptyStateLayout = struct {
    avatar: palette.Rect,
    title_y: f32,
    tagline_y: f32,
    pitch_y: f32,
    suggestions: [3]palette.Rect,
};

fn emptyStateLayout(conversation: palette.Rect) EmptyStateLayout {
    const s = companionScale();
    const content_w = @max(conversation.w - CONTENT_INSET * 2.0 * s, 0.0);
    const block_h = 74.0 * s + 26.0 * s + 22.0 * s + 66.0 * s + 3.0 * (EMPTY_ROW_HEIGHT + EMPTY_ROW_GAP) * s;
    const top = conversation.y + @max((conversation.h - block_h) * 0.4, 12.0 * s);
    const avatar_w = 70.0 * s;
    const avatar: palette.Rect = .{ .x = conversation.x + (conversation.w - avatar_w) * 0.5, .y = top, .w = avatar_w, .h = 72.0 * s };
    const title_y = avatar.y + avatar.h + 10.0 * s;
    const tagline_y = title_y + 26.0 * s;
    const pitch_y = tagline_y + 22.0 * s;
    var suggestions: [3]palette.Rect = undefined;
    var y = pitch_y + 66.0 * s;
    for (&suggestions) |*rect| {
        rect.* = .{ .x = conversation.x + CONTENT_INSET * s, .y = y, .w = content_w, .h = EMPTY_ROW_HEIGHT * s };
        y += (EMPTY_ROW_HEIGHT + EMPTY_ROW_GAP) * s;
    }
    return .{ .avatar = avatar, .title_y = title_y, .tagline_y = tagline_y, .pitch_y = pitch_y, .suggestions = suggestions };
}

// Empty conversation: the character introduces itself and offers real
// orchestration prompts.
fn renderEmptyState(state: *runtime.AppState, geometry: Geometry) void {
    const conversation = geometry.conversation;
    const s = companionScale();
    const chrome = theme.companionChrome();
    state.companion_controller.updateConversationExtent(0.0);
    const layout = emptyStateLayout(conversation);
    const appearance = activeAppearance(state);
    if (rectInside(layout.avatar, conversation)) {
        drawAvatar(state, avatarInSlot(layout.avatar, appearance.look), state.companion_controller.visualState(), appearance);
    }
    const name = state.companion_controller.identity.name.slice();
    const title = framePrint(state, "Hi, I'm {s}.", .{name});
    queueCenteredText(state, .{ .x = conversation.x, .y = layout.title_y, .w = conversation.w, .h = 22.0 * s }, title, color(chrome.text), 16.0 * s, .ui_bold, conversation);
    // Secondary tier in the app's muted text, not accent or the faint
    // subtle tier: tagline and pitch read like the rest of Verde's meta.
    queueCenteredText(state, .{ .x = conversation.x, .y = layout.tagline_y, .w = conversation.w, .h = 18.0 * s }, state.companion_controller.identity.autonomy.tagline(), color(chrome.text_muted), EMPTY_META_FONT * s, .ui, conversation);
    const pitch_w = @max(conversation.w - CONTENT_INSET * 4.0 * s, 0.0);
    const pitch = wrapText("I run Verde for you: I delegate work to chats in any workspace, watch them, and tell you when something needs you.", pitch_w, .ui, EMPTY_META_FONT * s, 3);
    for (pitch.lines[0..pitch.count], 0..) |line, index| {
        queueCenteredText(state, .{ .x = conversation.x, .y = layout.pitch_y + @as(f32, @floatFromInt(index)) * 19.0 * s, .w = conversation.w, .h = 19.0 * s }, line, color(chrome.text_muted), EMPTY_META_FONT * s, .ui, conversation);
    }
    // Suggestions are plain list rows like the app's menus and sidebar: no
    // card at rest, a neutral hover tint, primary text and a trailing chevron.
    const mouse_x = state.transcript_controller.palette_mouse_x;
    const mouse_y = state.transcript_controller.palette_mouse_y;
    for (layout.suggestions, 0..) |rect, index| {
        if (!rectInside(rect, conversation)) continue;
        const hovered = state.companion_controller.menu == .none and pointInRect(rect, mouse_x, mouse_y);
        if (hovered) queueRoundedRectClipped(state, rect, color(opaqueOver(surface(), chrome.menu_hover)), 8.0 * s, conversation);
        // Same inner padding on both sides: the chevron's right edge sits as
        // far inside the row as the label's left edge.
        const chevron = 14.0 * s;
        const pad = EMPTY_ROW_PAD * s;
        const text_w = @max(rect.w - pad * 2.0 - chevron - 8.0 * s, 0.0);
        queueText(state, .{ .x = rect.x + pad, .y = rect.y + (rect.h - 18.0 * s) * 0.5, .w = text_w, .h = 18.0 * s }, truncatedText(state, .ui, EMPTY_ROW_FONT * s, text_w, runtime.AppState.COMPANION_SUGGESTIONS[index]), color(chrome.text), EMPTY_ROW_FONT * s, rect);
        queueIcon(state, .{ .x = rect.x + rect.w - pad - chevron, .y = rect.y + (rect.h - chevron) * 0.5, .w = chevron, .h = chevron }, NF_COD_CHEVRON_RIGHT, color(if (hovered) chrome.text_muted else chrome.text_subtle), rect);
    }
}

// ---- scheduled tasks ----------------------------------------------------------

const ScheduleRowLayout = struct {
    /// Whole card, including the detail when expanded.
    card: palette.Rect,
    /// Summary area; a click here expands or collapses the detail.
    head: palette.Rect,
    text_x: f32,
    text_w: f32,
    /// Hit area of the enable switch (the track is drawn centered in it).
    toggle: palette.Rect,
    run: palette.Rect,
    delete: palette.Rect,
    confirm_label: palette.Rect,
    confirm_no: palette.Rect,
    confirm_yes: palette.Rect,
    /// Selectable name / prompt / last error; zero-sized when collapsed.
    detail: palette.Rect,
};

const SchedulesLayout = struct {
    title: palette.Rect,
    back: palette.Rect,
    /// Failure line under the title while rows are still listed.
    error_line: palette.Rect,
    /// Scroll viewport for the rows (and the empty / loading states).
    list: palette.Rect,
    rows: [controller.MAX_SCHEDULE_ROWS]ScheduleRowLayout,
    row_count: usize,
    /// "Showing 24 of 30" and the working hint, below the rows.
    footnote: palette.Rect,
};

/// The expanded row's selectable text, in display order.
const ScheduleBlocks = struct {
    row: ?usize = null,
    texts: [MAX_SCHEDULE_BLOCKS][]const u8 = undefined,
    captions: [MAX_SCHEDULE_BLOCKS][]const u8 = undefined,
    max_lines: [MAX_SCHEDULE_BLOCKS]usize = undefined,
    danger: [MAX_SCHEDULE_BLOCKS]bool = undefined,
    /// The daemon's text was longer than the panel keeps.
    clipped: [MAX_SCHEDULE_BLOCKS]bool = undefined,
    count: usize = 0,

    fn append(self: *ScheduleBlocks, caption: []const u8, text: []const u8, max_lines: usize, danger: bool, clipped: bool) void {
        if (self.count == MAX_SCHEDULE_BLOCKS or text.len == 0) return;
        self.captions[self.count] = caption;
        self.texts[self.count] = text;
        self.max_lines[self.count] = max_lines;
        self.danger[self.count] = danger;
        self.clipped[self.count] = clipped;
        self.count += 1;
    }
};

/// Positioned lines of the expanded detail; rendering, hit-testing,
/// highlight, and copy all read this one layout.
const ScheduleDetailLayout = struct {
    blocks: [MAX_SCHEDULE_BLOCKS]ItemTextLayout = undefined,
    captions: [MAX_SCHEDULE_BLOCKS]palette.Rect = undefined,
    count: usize = 0,
    height: f32 = 0.0,
};

const SchedulesEmptyLayout = struct {
    icon: palette.Rect,
    title_y: f32,
    hint: WrappedText,
    hint_y: f32,
    card: palette.Rect,
    caption_y: f32,
};

fn expandedScheduleBlocks(state: *runtime.AppState) ScheduleBlocks {
    const companion = &state.companion_controller;
    var blocks: ScheduleBlocks = .{};
    for (0..companion.schedule_count) |index| {
        if (!companion.scheduleExpanded(index)) continue;
        blocks.row = index;
        const row = &companion.schedules[index];
        blocks.append("NAME", row.name.slice(), SCHEDULE_NAME_MAX_LINES, false, false);
        blocks.append("PROMPT", row.prompt.slice(), SCHEDULE_PROMPT_MAX_LINES, false, row.prompt_truncated);
        blocks.append("LAST ERROR", row.last_error.slice(), SCHEDULE_ERROR_MAX_LINES, true, false);
        break;
    }
    return blocks;
}

fn scheduleDetailLayout(blocks: *const ScheduleBlocks, x: f32, y: f32, w: f32) ScheduleDetailLayout {
    const s = companionScale();
    const font = SCHEDULE_DETAIL_FONT * s;
    const line_h = font * LINE_HEIGHT_FACTOR;
    const text_x = x + 12.0 * s;
    const text_w = @max(w - 24.0 * s, 0.0);
    var layout: ScheduleDetailLayout = .{ .count = blocks.count };
    var cursor = y + 8.0 * s;
    for (0..blocks.count) |index| {
        layout.captions[index] = .{ .x = text_x, .y = cursor, .w = text_w, .h = 15.0 * s };
        cursor += 17.0 * s;
        const text = blocks.texts[index];
        const wrapped = wrapText(text, text_w, .ui, font, blocks.max_lines[index]);
        var block: ItemTextLayout = .{ .text = text, .truncated = wrapped.truncated or blocks.clipped[index] };
        var previous_end: usize = 0;
        for (wrapped.lines[0..wrapped.count], 0..) |line, line_index| {
            const offset = sliceOffset(text, line) orelse previous_end;
            previous_end = offset + line.len;
            block.lines[line_index] = .{ .x = text_x, .y = cursor + @as(f32, @floatFromInt(line_index)) * line_h, .w = text_w + 8.0 * s, .h = line_h, .text = line, .offset = offset, .role = .ui, .font = font };
        }
        block.count = wrapped.count;
        layout.blocks[index] = block;
        cursor += @as(f32, @floatFromInt(@max(wrapped.count, 1))) * line_h + 8.0 * s;
    }
    layout.height = cursor - y + 2.0 * s;
    return layout;
}

fn scheduleRowLayout(card: palette.Rect, confirming: bool, expanded: bool) ScheduleRowLayout {
    const s = companionScale();
    const head: palette.Rect = .{ .x = card.x, .y = card.y, .w = card.w, .h = @min(SCHEDULE_ROW_HEIGHT * s, card.h) };
    const right = card.x + card.w - 10.0 * s;
    const control_h = SCHEDULE_CONTROL_H * s;
    const control_y = head.y + (head.h - control_h) * 0.5;
    const delete: palette.Rect = .{ .x = right - control_h, .y = control_y, .w = control_h, .h = control_h };
    const run: palette.Rect = .{ .x = delete.x - 6.0 * s - SCHEDULE_RUN_W * s, .y = control_y, .w = SCHEDULE_RUN_W * s, .h = control_h };
    const toggle: palette.Rect = .{ .x = run.x - 10.0 * s - SCHEDULE_TOGGLE_W * s, .y = control_y, .w = SCHEDULE_TOGGLE_W * s, .h = control_h };
    const yes: palette.Rect = .{ .x = right - SCHEDULE_YES_W * s, .y = control_y, .w = SCHEDULE_YES_W * s, .h = control_h };
    const no: palette.Rect = .{ .x = yes.x - 6.0 * s - SCHEDULE_NO_W * s, .y = control_y, .w = SCHEDULE_NO_W * s, .h = control_h };
    const label_w = text_measure.textWidth(.ui_bold, 11.5 * s, "Delete?");
    const label: palette.Rect = .{ .x = no.x - 8.0 * s - label_w, .y = control_y, .w = label_w, .h = control_h };
    const text_x = card.x + 28.0 * s;
    const text_right = (if (confirming) label.x else toggle.x) - 10.0 * s;
    return .{
        .card = card,
        .head = head,
        .text_x = text_x,
        .text_w = @max(text_right - text_x, 0.0),
        .toggle = toggle,
        .run = run,
        .delete = delete,
        .confirm_label = label,
        .confirm_no = no,
        .confirm_yes = yes,
        .detail = if (expanded) .{ .x = card.x, .y = head.y + head.h, .w = card.w, .h = @max(card.h - head.h, 0.0) } else .{ .x = card.x, .y = head.y + head.h },
    };
}

fn scheduleFootnotes(state: *runtime.AppState) [2]?[]const u8 {
    const companion = &state.companion_controller;
    const name = companion.identity.name.slice();
    return .{
        if (companion.schedule_total > companion.schedule_count)
            framePrint(state, "Showing {d} of {d}. Ask {s} about the rest.", .{ companion.schedule_count, companion.schedule_total, name })
        else
            null,
        if (companion.presentation.working) framePrint(state, "{s} is working. Replies appear in the conversation.", .{name}) else null,
    };
}

/// Rows, controls, and the scroll extent of the schedules view. Clamps the
/// scroll before placing rows so a shrinking list never renders past its end.
fn schedulesLayout(state: *runtime.AppState, geometry: Geometry) SchedulesLayout {
    const s = companionScale();
    const companion = &state.companion_controller;
    const body = geometry.schedules;
    var layout: SchedulesLayout = undefined;
    layout.row_count = 0;
    const inner_w = @min(@max(body.w - CONTENT_INSET * 2.0 * s, 0.0), theme.scaledUi(READING_MAX_CSS));
    const inner_x = body.x + @max((body.w - inner_w) * 0.5, 0.0);
    layout.title = .{ .x = inner_x, .y = body.y + 6.0 * s, .w = inner_w, .h = 18.0 * s };
    const back_w = text_measure.textWidth(.ui_bold, 11.0 * s, "Back to chat") + 16.0 * s;
    layout.back = if (inner_w > back_w + 120.0 * s and body.h > SECTION_TITLE_HEIGHT * s)
        .{ .x = inner_x + inner_w - back_w, .y = layout.title.y - 3.0 * s, .w = back_w, .h = 22.0 * s }
    else
        .{ .x = inner_x + inner_w, .y = layout.title.y };
    var top = body.y + (SECTION_TITLE_HEIGHT + 6.0) * s;
    const show_error_line = companion.schedules_error.slice().len > 0 and companion.schedule_count > 0;
    layout.error_line = if (show_error_line) .{ .x = inner_x, .y = top, .w = inner_w, .h = 18.0 * s } else .{ .x = inner_x, .y = top };
    if (show_error_line) top += 22.0 * s;
    top = @min(top, body.y + body.h);
    layout.list = .{ .x = body.x, .y = top, .w = body.w, .h = @max(body.y + body.h - top, 0.0) };

    // Heights first, so the scroll can be clamped before anything is placed.
    const blocks = expandedScheduleBlocks(state);
    const detail_h: f32 = if (blocks.row != null) scheduleDetailLayout(&blocks, 0.0, 0.0, inner_w).height else 0.0;
    var content_h: f32 = 4.0 * s;
    for (0..companion.schedule_count) |index| {
        content_h += SCHEDULE_ROW_HEIGHT * s + SCHEDULE_ROW_GAP * s;
        if (blocks.row != null and blocks.row.? == index) content_h += detail_h;
    }
    const notes = scheduleFootnotes(state);
    var note_count: usize = 0;
    for (notes) |note| {
        if (note != null) note_count += 1;
    }
    const footnote_h: f32 = if (note_count > 0 and companion.schedule_count > 0) @as(f32, @floatFromInt(note_count)) * 16.0 * s + 6.0 * s else 0.0;
    content_h += footnote_h + 4.0 * s;
    companion.schedules_max_scroll = if (companion.schedule_count == 0) 0.0 else @max(content_h - layout.list.h, 0.0);
    companion.schedules_scroll_y = std.math.clamp(companion.schedules_scroll_y, 0.0, companion.schedules_max_scroll);

    var y = layout.list.y + 4.0 * s - companion.schedules_scroll_y;
    for (0..companion.schedule_count) |index| {
        const expanded = blocks.row != null and blocks.row.? == index;
        const card: palette.Rect = .{ .x = inner_x, .y = y, .w = inner_w, .h = SCHEDULE_ROW_HEIGHT * s + (if (expanded) detail_h else 0.0) };
        layout.rows[index] = scheduleRowLayout(card, companion.scheduleConfirming(index), expanded);
        layout.row_count += 1;
        y += card.h + SCHEDULE_ROW_GAP * s;
    }
    layout.footnote = .{ .x = inner_x, .y = y, .w = inner_w, .h = footnote_h };
    return layout;
}

fn schedulesEmptyLayout(state: *runtime.AppState, list: palette.Rect) SchedulesEmptyLayout {
    const s = companionScale();
    const content_w = @max(list.w - CONTENT_INSET * 4.0 * s, 0.0);
    const hint_text = framePrint(state, "Ask {s} to schedule something, e.g. 'every weekday at 9 check CI'.", .{state.companion_controller.identity.name.slice()});
    const hint = wrapText(hint_text, content_w, .ui, 11.5 * s, 3);
    const hint_h = @as(f32, @floatFromInt(hint.count)) * 16.0 * s;
    const block_h = 28.0 * s + 10.0 * s + 28.0 * s + hint_h + 14.0 * s + SUGGESTION_HEIGHT * s + 6.0 * s + 16.0 * s;
    const top = list.y + @max((list.h - block_h) * 0.4, 12.0 * s);
    const icon: palette.Rect = .{ .x = list.x + (list.w - 28.0 * s) * 0.5, .y = top, .w = 28.0 * s, .h = 28.0 * s };
    const title_y = icon.y + icon.h + 10.0 * s;
    const hint_y = title_y + 28.0 * s;
    const card: palette.Rect = .{ .x = list.x + CONTENT_INSET * s, .y = hint_y + hint_h + 14.0 * s, .w = @max(list.w - CONTENT_INSET * 2.0 * s, 0.0), .h = SUGGESTION_HEIGHT * s };
    return .{ .icon = icon, .title_y = title_y, .hint = hint, .hint_y = hint_y, .card = card, .caption_y = card.y + card.h + 6.0 * s };
}

fn registerScheduleHits(state: *runtime.AppState, geometry: Geometry) void {
    const companion = &state.companion_controller;
    const layout = schedulesLayout(state, geometry);
    companion.addHit(geometry.schedules, .body);
    companion.addHit(layout.back, .schedules_view);
    if (layout.row_count == 0) {
        if (companion.schedules_loaded and companion.schedules_error.slice().len == 0) {
            const empty = schedulesEmptyLayout(state, layout.list);
            if (rectInside(empty.card, layout.list)) companion.addHit(empty.card, .schedule_suggestion);
        }
        return;
    }
    for (layout.rows[0..layout.row_count], 0..) |row, index| {
        if (intersectRects(row.head, layout.list)) |visible| companion.addIndexedHit(visible, .schedule_expand, index);
        const Control = struct { rect: palette.Rect, action: controller.HitAction };
        const controls: [3]Control = if (companion.scheduleConfirming(index))
            .{ .{ .rect = row.confirm_no, .action = .schedule_delete_cancel }, .{ .rect = row.confirm_yes, .action = .schedule_delete_confirm }, .{ .rect = .{}, .action = .body } }
        else
            .{ .{ .rect = row.toggle, .action = .schedule_toggle }, .{ .rect = row.run, .action = .schedule_run }, .{ .rect = row.delete, .action = .schedule_delete } };
        for (controls) |control| {
            if (intersectRects(control.rect, layout.list)) |visible| companion.addIndexedHit(visible, control.action, index);
        }
    }
}

// Scheduled tasks: each daemon schedule with its repeat, next run, and last
// result, plus enable, Run now, and an inline-confirmed delete. An expanded
// row shows its selectable name and prompt. Replaces the conversation, so
// the composer below stays free to ask the companion for a new one.
fn renderSchedules(state: *runtime.AppState, geometry: Geometry) void {
    const body = geometry.schedules;
    if (body.w <= 0.0 or body.h <= 0.0) return;
    const s = companionScale();
    const chrome = theme.companionChrome();
    const companion = &state.companion_controller;
    const layout = schedulesLayout(state, geometry);

    const title = if (companion.schedule_total > 0) framePrint(state, "SCHEDULED TASKS · {d}", .{companion.schedule_total}) else "SCHEDULED TASKS";
    const title_w = @max(layout.back.x - layout.title.x - 8.0 * s, 0.0);
    queueBoldText(state, .{ .x = layout.title.x + 2.0 * s, .y = layout.title.y + 2.0 * s, .w = title_w, .h = 16.0 * s }, truncatedText(state, .ui_bold, 12.0 * s, title_w, title), color(chrome.text_muted), 12.0 * s, body);
    if (layout.back.w > 0.0) queueCenteredText(state, layout.back, "Back to chat", color(chrome.accent), 11.0 * s, .ui_bold, layout.back);
    const failure = companion.schedules_error.slice();
    if (layout.error_line.h > 0.0) {
        queueText(state, layout.error_line, truncatedText(state, .ui, 12.0 * s, layout.error_line.w, singleLineText(state, failure)), color(chrome.danger), 12.0 * s, layout.error_line);
    }
    const list = layout.list;
    if (list.h <= 0.0) return;

    if (layout.row_count == 0) {
        if (failure.len > 0) {
            renderSchedulesMessage(state, list, failure, chrome.danger);
        } else if (!companion.schedules_loaded) {
            renderSchedulesMessage(state, list, "Loading scheduled tasks…", chrome.text_subtle);
        } else {
            renderSchedulesEmpty(state, list);
        }
        return;
    }
    const now_ms = platform_runtime.unixTimestampMs();
    for (0..layout.row_count) |index| renderScheduleRow(state, &layout, index, now_ms);
    if (layout.footnote.h > 0.0) {
        var y = layout.footnote.y + 2.0 * s;
        for (scheduleFootnotes(state)) |maybe_note| {
            const note = maybe_note orelse continue;
            const rect: palette.Rect = .{ .x = layout.footnote.x + 2.0 * s, .y = y, .w = layout.footnote.w, .h = 15.0 * s };
            if (intersectRects(rect, list) != null) queueText(state, rect, truncatedText(state, .ui, 10.5 * s, rect.w, note), color(chrome.text_subtle), 10.5 * s, list);
            y += 16.0 * s;
        }
    }
    if (companion.schedules_scroll_y > 1.0) renderFade(state, list, true);
    if (companion.schedules_max_scroll - companion.schedules_scroll_y > 1.0) renderFade(state, list, false);
}

/// Loading or a list failure, centered in the list area.
fn renderSchedulesMessage(state: *runtime.AppState, list: palette.Rect, message: []const u8, fill: [4]f32) void {
    const s = companionScale();
    const wrapped = wrapText(singleLineText(state, message), @max(list.w - CONTENT_INSET * 4.0 * s, 0.0), .ui, 11.5 * s, 4);
    const line_h = 16.0 * s;
    const top = list.y + @max((list.h - @as(f32, @floatFromInt(wrapped.count)) * line_h) * 0.4, 8.0 * s);
    for (wrapped.lines[0..wrapped.count], 0..) |line, index| {
        queueCenteredText(state, .{ .x = list.x, .y = top + @as(f32, @floatFromInt(index)) * line_h, .w = list.w, .h = line_h }, line, color(fill), 11.5 * s, .ui, list);
    }
}

// Empty schedules: how to make one, and an example that fills the composer.
fn renderSchedulesEmpty(state: *runtime.AppState, list: palette.Rect) void {
    const s = companionScale();
    const chrome = theme.companionChrome();
    const empty = schedulesEmptyLayout(state, list);
    if (rectInside(empty.icon, list)) queueIcon(state, empty.icon, NF_COD_WATCH, color(chrome.accent), list);
    queueCenteredText(state, .{ .x = list.x, .y = empty.title_y, .w = list.w, .h = 20.0 * s }, "No scheduled tasks yet", color(chrome.text), 14.0 * s, .ui_bold, list);
    for (empty.hint.lines[0..empty.hint.count], 0..) |line, index| {
        queueCenteredText(state, .{ .x = list.x, .y = empty.hint_y + @as(f32, @floatFromInt(index)) * 16.0 * s, .w = list.w, .h = 16.0 * s }, line, color(chrome.text_subtle), 11.5 * s, .ui, list);
    }
    const card = empty.card;
    if (!rectInside(card, list)) return;
    queuePanel(state, card, color(chrome.surface_deep), color(hairline()), 10.0 * s, 1.0 * s);
    const text_w = @max(card.w - 36.0 * s, 0.0);
    queueText(state, .{ .x = card.x + 12.0 * s, .y = card.y + (card.h - 17.0 * s) * 0.5, .w = text_w, .h = 17.0 * s }, truncatedText(state, .ui, 11.5 * s, text_w, SCHEDULE_SUGGESTION), color(chrome.text), 11.5 * s, card);
    queueText(state, .{ .x = card.x + card.w - 22.0 * s, .y = card.y + (card.h - 17.0 * s) * 0.5, .w = 14.0 * s, .h = 17.0 * s }, "✎", color(chrome.accent), 11.5 * s, card);
    const caption: palette.Rect = .{ .x = list.x, .y = empty.caption_y, .w = list.w, .h = 15.0 * s };
    if (rectInside(caption, list)) queueCenteredText(state, caption, "Puts it in the message box to edit before sending.", color(chrome.text_subtle), 10.5 * s, .ui, list);
}

fn scheduleStatusColor(chrome: theme.CompanionChrome, status: controller.ScheduleStatus) [4]f32 {
    return switch (status) {
        .failed => chrome.danger,
        .queued, .late => chrome.warning,
        .ok => chrome.identity_fg,
        .never, .unknown => chrome.text_subtle,
    };
}

// One schedule card: status dot, name, repeat and next run, last result, and
// the switch / Run / × controls (or the inline "Delete?" Yes / No).
fn renderScheduleRow(state: *runtime.AppState, layout: *const SchedulesLayout, index: usize, now_ms: i64) void {
    const s = companionScale();
    const chrome = theme.companionChrome();
    const companion = &state.companion_controller;
    const row = &companion.schedules[index];
    const rl = layout.rows[index];
    const clip = intersectRects(rl.card, layout.list) orelse return;
    const expanded = companion.scheduleExpanded(index);
    const border = if (expanded) opaqueOver(chrome.surface_deep, theme.withAlpha(chrome.accent, 110)) else hairline();
    queuePanelClipped(state, rl.card, color(chrome.surface_deep), color(border), 10.0 * s, 1.0 * s, layout.list);

    const dot_color = if (!row.enabled) chrome.text_subtle else if (row.last_status == .failed) chrome.danger else chrome.accent;
    queueRoundedRectClipped(state, .{ .x = rl.card.x + 12.0 * s, .y = rl.head.y + 13.0 * s, .w = 8.0 * s, .h = 8.0 * s }, color(dot_color), 4.0 * s, clip);
    var buffer: [96]u8 = undefined;
    const name = singleLineText(state, row.name.slice());
    queueBoldText(state, .{ .x = rl.text_x, .y = rl.head.y + 7.0 * s, .w = rl.text_w, .h = 17.0 * s }, truncatedText(state, .ui_bold, 12.5 * s, rl.text_w, name), color(if (row.enabled) chrome.text else chrome.text_muted), 12.5 * s, clip);
    const when = framePrint(state, "{s} · {s}", .{ row.repeat_text.slice(), controller.formatScheduleNext(&buffer, row.enabled, row.next_run_ms, now_ms) });
    queueText(state, .{ .x = rl.text_x, .y = rl.head.y + 25.0 * s, .w = rl.text_w, .h = 15.0 * s }, truncatedText(state, .ui, META_FONT * s, rl.text_w, when), color(chrome.text_muted), META_FONT * s, clip);
    const last = framePrint(state, "{s}", .{controller.formatScheduleLast(&buffer, row.last_status, row.last_run_ms, now_ms)});
    queueText(state, .{ .x = rl.text_x, .y = rl.head.y + 41.0 * s, .w = rl.text_w, .h = 14.0 * s }, truncatedText(state, .ui, 10.5 * s, rl.text_w, last), color(scheduleStatusColor(chrome, row.last_status)), 10.5 * s, clip);

    if (companion.scheduleConfirming(index)) {
        queueBoldText(state, .{ .x = rl.confirm_label.x, .y = rl.confirm_label.y + (rl.confirm_label.h - 16.0 * s) * 0.5, .w = rl.confirm_label.w + 1.0, .h = 16.0 * s }, "Delete?", color(chrome.danger), 11.5 * s, clip);
        queuePanelClipped(state, rl.confirm_no, color(surface()), color(chrome.border), 8.0 * s, 1.0 * s, clip);
        queueCenteredText(state, rl.confirm_no, "No", color(chrome.text), 11.0 * s, .ui_bold, clip);
        queueRoundedRectClipped(state, rl.confirm_yes, color(chrome.danger), 8.0 * s, clip);
        queueCenteredText(state, rl.confirm_yes, "Yes", color(surface()), 11.0 * s, .ui_bold, clip);
    } else {
        // Enable switch: an accent pill with the knob right when on.
        const track_h = SCHEDULE_TOGGLE_H * s;
        const track: palette.Rect = .{ .x = rl.toggle.x, .y = rl.toggle.y + (rl.toggle.h - track_h) * 0.5, .w = rl.toggle.w, .h = track_h };
        queuePanelClipped(state, track, color(if (row.enabled) chrome.accent else surface()), color(if (row.enabled) chrome.accent else chrome.border), track_h * 0.5, 1.0 * s, clip);
        const knob = track_h - 6.0 * s;
        const knob_x = if (row.enabled) track.x + track.w - 3.0 * s - knob else track.x + 3.0 * s;
        queueRoundedRectClipped(state, .{ .x = knob_x, .y = track.y + 3.0 * s, .w = knob, .h = knob }, color(if (row.enabled) chrome.accent_fg else chrome.text_subtle), knob * 0.5, clip);
        const pending = companion.schedulePending(index);
        queuePanelClipped(state, rl.run, color(surface()), color(chrome.border), 8.0 * s, 1.0 * s, clip);
        queueCenteredText(state, rl.run, if (pending) "…" else "Run", color(if (pending) chrome.text_subtle else chrome.text), 11.0 * s, .ui_bold, clip);
        queuePanelClipped(state, rl.delete, color(surface()), color(hairline()), 7.0 * s, 1.0 * s, clip);
        const icon = 12.0 * s;
        queueIcon(state, .{ .x = rl.delete.x + (rl.delete.w - icon) * 0.5, .y = rl.delete.y + (rl.delete.h - icon) * 0.5, .w = icon, .h = icon }, NF_COD_CLOSE, color(chrome.text_muted), clip);
    }
    if (expanded) renderScheduleDetail(state, rl.detail, clip);
}

// Expanded detail: captioned, selectable name, prompt, and last error.
fn renderScheduleDetail(state: *runtime.AppState, detail: palette.Rect, clip: palette.Rect) void {
    const s = companionScale();
    const chrome = theme.companionChrome();
    const stroke = snappedStroke(1.0 * s);
    const divider: palette.Rect = .{ .x = detail.x + 10.0 * s, .y = @round(detail.y), .w = @max(detail.w - 20.0 * s, 0.0), .h = stroke };
    if (intersectRects(divider, clip)) |visible_divider| {
        queueRect(state, visible_divider, color(hairline()));
    }
    const blocks = expandedScheduleBlocks(state);
    const layout = scheduleDetailLayout(&blocks, detail.x, detail.y, detail.w);
    for (0..layout.count) |index| {
        queueBoldText(state, layout.captions[index], blocks.captions[index], color(chrome.text_muted), 12.0 * s, clip);
        const block = &layout.blocks[index];
        renderTextSelection(state, index, block, clip);
        const fill = color(if (blocks.danger[index]) chrome.danger else chrome.text);
        for (block.lines[0..block.count], 0..) |line, line_index| {
            const shown = if (line_index + 1 == block.count and block.truncated) framePrint(state, "{s} …", .{line.text}) else line.text;
            state.palette_overlay_batch.roleText(state.allocator, nonNegativeRect(.{ .x = line.x, .y = line.y, .w = line.w, .h = line.h }), shown, fill, line.font, line.role, null, nonNegativeRect(clip)) catch |err| log.warn("failed to queue text: {s}", .{@errorName(err)});
        }
    }
}

/// Where selectable text can start: the conversation, or the expanded
/// schedule's visible detail.
fn textArea(state: *runtime.AppState, geometry: Geometry) palette.Rect {
    if (state.companion_controller.view != .schedules) return geometry.conversation;
    const blocks = expandedScheduleBlocks(state);
    const row = blocks.row orelse return .{};
    const layout = schedulesLayout(state, geometry);
    if (row >= layout.row_count) return .{};
    return intersectRects(layout.rows[row].detail, layout.list) orelse .{};
}

fn textPointAt(state: *runtime.AppState, geometry: Geometry, x: f32, y: f32) ?controller.TextPoint {
    if (state.companion_controller.view == .schedules) return schedulePointAt(state, geometry, x, y);
    return conversationPointAt(state, geometry.conversation, x, y);
}

fn expandedDetailLayout(state: *runtime.AppState, geometry: Geometry, blocks: *const ScheduleBlocks) ?struct { detail: ScheduleDetailLayout, list: palette.Rect } {
    const row = blocks.row orelse return null;
    const layout = schedulesLayout(state, geometry);
    if (row >= layout.row_count) return null;
    const detail = layout.rows[row].detail;
    return .{ .detail = scheduleDetailLayout(blocks, detail.x, detail.y, detail.w), .list = layout.list };
}

/// Caret position in the expanded detail, clamped into its blocks.
fn schedulePointAt(state: *runtime.AppState, geometry: Geometry, x: f32, y: f32) ?controller.TextPoint {
    const blocks = expandedScheduleBlocks(state);
    const found = expandedDetailLayout(state, geometry, &blocks) orelse return null;
    const detail = &found.detail;
    if (detail.count == 0) return null;
    for (detail.blocks[0..detail.count], 0..) |*block, index| {
        if (block.count == 0) continue;
        if (y < block.lines[0].y) return .{ .item = index, .offset = 0 };
        const last = block.lines[block.count - 1];
        if (y >= last.y + last.h) continue;
        for (block.lines[0..block.count]) |line| {
            if (y < line.y + line.h) return .{ .item = index, .offset = @min(line.offset + lineByteAtX(line, x), block.text.len) };
        }
    }
    const last_index = detail.count - 1;
    return .{ .item = last_index, .offset = detail.blocks[last_index].text.len };
}

/// True when (x, y) sits on a drawn line of the expanded schedule detail.
fn overScheduleText(state: *runtime.AppState, x: f32, y: f32) bool {
    const companion = &state.companion_controller;
    if (companion.view != .schedules) return false;
    const geometry = computeGeometry(state, companion.frame_width, companion.frame_height);
    const blocks = expandedScheduleBlocks(state);
    const found = expandedDetailLayout(state, geometry, &blocks) orelse return false;
    if (!pointInRect(found.list, x, y)) return false;
    for (found.detail.blocks[0..found.detail.count]) |*block| {
        for (block.lines[0..block.count]) |line| {
            const w = text_measure.textWidth(line.role, line.font, line.text) + line.font * 0.5;
            if (x >= line.x and x <= line.x + w and y >= line.y and y < line.y + line.h) return true;
        }
    }
    return false;
}

/// What the schedule icon controls do, on hover.
fn scheduleTooltipAt(state: *runtime.AppState, geometry: Geometry, x: f32, y: f32) ?struct { target: palette.Rect, label: []const u8 } {
    const companion = &state.companion_controller;
    if (companion.view != .schedules or !pointInRect(geometry.schedules, x, y)) return null;
    const layout = schedulesLayout(state, geometry);
    if (!pointInRect(layout.list, x, y)) return null;
    for (layout.rows[0..layout.row_count], 0..) |row, index| {
        if (companion.scheduleConfirming(index)) continue;
        if (pointInRect(row.delete, x, y)) return .{ .target = row.delete, .label = "Delete" };
        if (pointInRect(row.run, x, y)) return .{ .target = row.run, .label = "Run now" };
        if (pointInRect(row.toggle, x, y)) return .{ .target = row.toggle, .label = if (companion.schedules[index].enabled) "Pause" else "Resume" };
    }
    return null;
}

fn renderScheduleTooltip(state: *runtime.AppState, geometry: Geometry) void {
    const tip = scheduleTooltipAt(state, geometry, state.transcript_controller.palette_mouse_x, state.transcript_controller.palette_mouse_y) orelse return;
    renderTooltip(state, geometry.window, tip.target, tip.label);
}

// ---- menus ------------------------------------------------------------------

const CompanionMenuLayout = struct {
    menu: palette.Rect,
    rows: [companion_roster.MAX_COMPANIONS]palette.Rect,
    row_count: usize,
    edit: palette.Rect,
    rename: palette.Rect,
    orders: palette.Rect,
    new_conversation: palette.Rect,
    /// Zero-sized when the roster is full.
    new_companion: palette.Rect,
    remove: palette.Rect,
};

fn companionMenuLayout(state: *runtime.AppState, geometry: Geometry) CompanionMenuLayout {
    const s = companionScale();
    const companion = &state.companion_controller;
    const pure_switcher = state.companionMainViewActive();
    const menu_w = @min(if (pure_switcher) 256.0 * s else 300.0 * s, @max(geometry.header.w - 24.0 * s, 200.0 * s));
    const row_count = companion.roster_row_count;
    var layout: CompanionMenuLayout = .{
        .menu = .{},
        .rows = undefined,
        .row_count = row_count,
        .edit = .{},
        .rename = .{},
        .orders = .{},
        .new_conversation = .{},
        .new_companion = .{},
        .remove = .{},
    };
    const x = geometry.header.x + 12.0 * s;
    const inner_x = x + 6.0 * s;
    const inner_w = menu_w - 12.0 * s;
    const menu_top = geometry.header.y + geometry.header.h - 2.0 * s;
    var y = menu_top + 6.0 * s;
    for (0..row_count) |index| {
        layout.rows[index] = .{ .x = inner_x, .y = y, .w = inner_w, .h = MENU_ROW_HEIGHT * s };
        y += MENU_ROW_HEIGHT * s;
    }
    if (pure_switcher) {
        if (companion.identity.count < companion_roster.MAX_COMPANIONS) {
            y += 6.0 * s;
            layout.new_companion = .{ .x = inner_x, .y = y, .w = inner_w, .h = MENU_ACTION_HEIGHT * s };
            y += MENU_ACTION_HEIGHT * s;
        }
        layout.menu = .{ .x = x, .y = menu_top, .w = menu_w, .h = y + 6.0 * s - menu_top };
        return layout;
    }
    y += 8.0 * s;
    layout.edit = .{ .x = inner_x, .y = y, .w = inner_w, .h = MENU_ROW_HEIGHT * s };
    y += MENU_ROW_HEIGHT * s;
    layout.rename = .{ .x = inner_x, .y = y, .w = inner_w, .h = MENU_ACTION_HEIGHT * s };
    y += MENU_ACTION_HEIGHT * s;
    layout.orders = .{ .x = inner_x, .y = y, .w = inner_w, .h = MENU_ROW_HEIGHT * s };
    y += MENU_ROW_HEIGHT * s + 4.0 * s;
    layout.new_conversation = .{ .x = inner_x, .y = y, .w = inner_w, .h = MENU_ACTION_HEIGHT * s };
    y += MENU_ACTION_HEIGHT * s;
    if (companion.identity.count < companion_roster.MAX_COMPANIONS) {
        layout.new_companion = .{ .x = inner_x, .y = y, .w = inner_w, .h = MENU_ACTION_HEIGHT * s };
        y += MENU_ACTION_HEIGHT * s;
    }
    layout.remove = .{ .x = inner_x, .y = y, .w = inner_w, .h = MENU_ACTION_HEIGHT * s };
    y += MENU_ACTION_HEIGHT * s;
    layout.menu = .{ .x = x, .y = menu_top, .w = menu_w, .h = y + 6.0 * s - menu_top };
    return layout;
}

/// Hits plus keyboard stops (rows, then actions) for the companion menu.
fn registerCompanionMenuHits(state: *runtime.AppState, geometry: Geometry) void {
    const companion = &state.companion_controller;
    const layout = companionMenuLayout(state, geometry);
    companion.sheet.stop_count = 0;
    companion.addHit(geometry.window, .menu_dismiss);
    companion.addHit(layout.menu, .body);
    for (layout.rows[0..layout.row_count], 0..) |rect, index| addMenuHit(companion, rect, .menu_select_companion, index);
    addMenuHit(companion, layout.edit, .menu_edit, 0);
    addMenuHit(companion, layout.rename, .menu_rename, 0);
    addMenuHit(companion, layout.orders, .menu_orders, 0);
    addMenuHit(companion, layout.new_conversation, .menu_new_conversation, 0);
    addMenuHit(companion, layout.new_companion, .menu_new_companion, 0);
    addMenuHit(companion, layout.remove, .menu_remove, 0);
}

fn addMenuHit(companion: *controller, rect: palette.Rect, action: controller.HitAction, index: usize) void {
    if (rect.w <= 0.0 or rect.h <= 0.0) return;
    companion.addIndexedHit(rect, action, index);
    companion.sheet.addStop(.{ .action = action, .index = index, .rect = rect });
}

fn renderMenuSurface(state: *runtime.AppState, rect: palette.Rect) void {
    const s = companionScale();
    const chrome = theme.companionChrome();
    queueRoundedRect(state, offsetRect(rect, 0.0, 6.0 * s), color(theme.scrim(0.22)), 12.0 * s);
    queuePanel(state, rect, color(chrome.surface_deep), color(chrome.menu_border), 12.0 * s, 1.0 * s);
}

fn renderMenuAction(state: *runtime.AppState, rect: palette.Rect, label: []const u8, danger: bool) void {
    if (rect.w <= 0.0) return;
    const s = companionScale();
    const chrome = theme.companionChrome();
    queueText(state, .{ .x = rect.x + 10.0 * s, .y = rect.y + (rect.h - 17.0 * s) * 0.5, .w = rect.w - 20.0 * s, .h = 17.0 * s }, label, color(if (danger) chrome.danger else chrome.text), 12.0 * s, rect);
}

/// Pointer hover or keyboard focus fill for a menu row.
fn renderMenuRowHighlight(state: *runtime.AppState, rect: palette.Rect, action: controller.HitAction, index: usize) void {
    if (rect.w <= 0.0) return;
    const s = companionScale();
    const chrome = theme.companionChrome();
    const companion = &state.companion_controller;
    const focused = companion.sheet.focus_visible and companion.sheet.focusIs(action, index);
    const hovered = pointInRect(rect, state.transcript_controller.palette_mouse_x, state.transcript_controller.palette_mouse_y);
    if (focused or hovered) queueRoundedRect(state, rect, color(opaqueOver(chrome.surface_deep, chrome.menu_selected)), 8.0 * s);
    if (focused) renderFocusRing(state, rect, 8.0 * s);
}

// Companion picker: switch, edit (appearance and reach), rename, orders,
// add, or delete.
fn renderCompanionMenu(state: *runtime.AppState, geometry: Geometry) void {
    const s = companionScale();
    const chrome = theme.companionChrome();
    const companion = &state.companion_controller;
    const layout = companionMenuLayout(state, geometry);
    renderMenuSurface(state, layout.menu);
    for (companion.roster_rows[0..layout.row_count], 0..) |*row, index| {
        const rect = layout.rows[index];
        if (row.active) queueRoundedRect(state, rect, color(opaqueOver(chrome.surface_deep, chrome.menu_selected)), 8.0 * s);
        renderMenuRowHighlight(state, rect, .menu_select_companion, index);
        const slot: palette.Rect = .{ .x = rect.x + 6.0 * s, .y = rect.y + 4.0 * s, .w = 30.0 * s, .h = rect.h - 8.0 * s };
        drawAvatarWith(state, avatarInSlot(slot, row.appearance.look), .{ .pose = .idle, .show_approval = false, .show_failure = false }, row.appearance, .{ .thumbnail = true });
        const text_x = rect.x + 46.0 * s;
        const text_w = @max(rect.w - 46.0 * s - 28.0 * s, 0.0);
        queueBoldText(state, .{ .x = text_x, .y = rect.y + 4.0 * s, .w = text_w, .h = 17.0 * s }, truncatedText(state, .ui_bold, 12.5 * s, text_w, row.name.slice()), color(chrome.text), 12.5 * s, rect);
        queueText(state, .{ .x = text_x, .y = rect.y + 21.0 * s, .w = text_w, .h = 15.0 * s }, truncatedText(state, .ui, 10.5 * s, text_w, row.appearance.look.label()), color(chrome.text_subtle), 10.5 * s, rect);
        if (row.active) queueText(state, .{ .x = rect.x + rect.w - 22.0 * s, .y = rect.y + 11.0 * s, .w = 14.0 * s, .h = 17.0 * s }, "✓", color(chrome.accent), 12.0 * s, rect);
    }
    const name = companion.identity.name.slice();
    if (layout.edit.w > 0.0) {
        queueRect(state, .{ .x = layout.menu.x + 10.0 * s, .y = layout.edit.y - 5.0 * s, .w = layout.menu.w - 20.0 * s, .h = 1.0 * s }, color(hairline()));
        const rect = layout.edit;
        renderMenuRowHighlight(state, rect, .menu_edit, 0);
        const text_w = @max(rect.w - 20.0 * s, 0.0);
        queueText(state, .{ .x = rect.x + 10.0 * s, .y = rect.y + 4.0 * s, .w = text_w, .h = 17.0 * s }, framePrint(state, "Edit {s}…", .{name}), color(chrome.text), 12.0 * s, rect);
        queueText(state, .{ .x = rect.x + 10.0 * s, .y = rect.y + 21.0 * s, .w = text_w, .h = 15.0 * s }, "Look, color, and which workspaces it works in", color(chrome.text_muted), 11.5 * s, rect);
    } else if (layout.new_companion.w > 0.0 and layout.row_count > 0) {
        queueRect(state, .{ .x = layout.menu.x + 10.0 * s, .y = layout.new_companion.y - 4.0 * s, .w = layout.menu.w - 20.0 * s, .h = 1.0 * s }, color(hairline()));
    }
    if (layout.rename.w > 0.0) {
        renderMenuRowHighlight(state, layout.rename, .menu_rename, 0);
        renderMenuAction(state, layout.rename, framePrint(state, "Rename {s}…", .{name}), false);
    }
    if (layout.orders.w > 0.0) {
        const rect = layout.orders;
        renderMenuRowHighlight(state, rect, .menu_orders, 0);
        const text_w = @max(rect.w - 20.0 * s, 0.0);
        queueText(state, .{ .x = rect.x + 10.0 * s, .y = rect.y + 4.0 * s, .w = text_w, .h = 17.0 * s }, "Standing orders…", color(chrome.text), 12.0 * s, rect);
        const orders = companion.identity.orders.slice();
        queueText(state, .{ .x = rect.x + 10.0 * s, .y = rect.y + 21.0 * s, .w = text_w, .h = 15.0 * s }, truncatedText(state, .ui, 11.5 * s, text_w, if (orders.len > 0) orders else "None yet. Rules it follows on every turn."), color(chrome.text_muted), 11.5 * s, rect);
    }
    if (layout.new_conversation.w > 0.0) {
        renderMenuRowHighlight(state, layout.new_conversation, .menu_new_conversation, 0);
        renderMenuAction(state, layout.new_conversation, "✎ New conversation", false);
    }
    if (layout.new_companion.w > 0.0) {
        renderMenuRowHighlight(state, layout.new_companion, .menu_new_companion, 0);
        renderMenuAction(state, layout.new_companion, "+ New companion", false);
    }
    if (layout.remove.w > 0.0) {
        renderMenuRowHighlight(state, layout.remove, .menu_remove, 0);
        const remove_label = if (companion.remove_armed)
            framePrint(state, "Delete {s} and its conversation? Click again", .{name})
        else
            framePrint(state, "Delete {s}", .{name});
        renderMenuAction(state, layout.remove, truncatedText(state, .ui, 12.0 * s, layout.remove.w - 20.0 * s, remove_label), true);
    }
}

// ---- companion main view in the workspace (R2.2) ------------------------------
//
// With the Companions workspace selected, the companion's thread shows in a
// normal chat pane (transcript and composer). The panes give up a header
// band on top (`paneTopReserve`) and the tab rail on the right
// (`paneReserve`); this section draws both and takes their input.

// The tab inspector owns companion tab bodies (`inspector_body`), while the
// center chat pane's single 56px header (`main_header_rect`) always holds
// Juniper's switcher and "⋯" menu regardless of inspector state.
pub var inspector_body: palette.Rect = .{};
pub var main_header_rect: palette.Rect = .{};
pub var main_header_right_reserve: f32 = 0.0;

/// Floating bottom-right bubble: hidden in companion main view always, hidden
/// while the expanded sidebar already shows the Companions section, and hidden
/// when the top navigation bar already carries the Companion entry pill. Shown
/// only as a fallback when both the sidebar and top bar are hidden.
pub fn floatingDockVisible(state: *const runtime.AppState) bool {
    if (!state.isCompanionEnabled()) return false;
    if (state.companionMainViewActive()) return false;
    if (@import("workspace_strip.zig").isVisible(state)) return false;
    return state.isSidebarHidden() or state.isSidebarCollapsed();
}

/// Hands keyboard focus from the right-inspector labeled tab strip straight
/// into the companion tab's interactive body controls (single Ctrl+F6 -> Tab
/// inspector loop).
pub fn focusInspectorBody(state: *runtime.AppState) bool {
    const companion = &state.companion_controller;
    if (!state.companionMainViewActive() or companion.main_stop_count == 0) return false;
    for (companion.main_stops[0..companion.main_stop_count]) |stop| {
        if (stop.action == .companion_menu or stop.action == .full_more or stop.action == .full_scope or stop.action == .brain_menu or stop.action == .full_tab) continue;
        companion.main_focus = stop;
        companion.main_focus_visible = true;
        state.blurPaletteComposer();
        state.markDirty();
        return true;
    }
    return false;
}

fn mainRailWidth(state: *const runtime.AppState, panes: palette.Rect) f32 {
    _ = state;
    _ = panes;
    return 0;
}

pub fn paneTopReserve(state: *const runtime.AppState, panes: palette.Rect) f32 {
    _ = state;
    _ = panes;
    return 0;
}

/// Main-view geometry in the shape the full-view helpers take; null when
/// the main view is not showing. The single 56px center header stays active
/// even when the right inspector is closed or switched to workspace tools.
fn mainViewGeometry(state: *runtime.AppState) ?Geometry {
    if (!state.companionMainViewActive() or needs_view.isOpen()) return null;
    const area = inspector_body;
    const has_inspector = state.isSidePanelOpen() and state.companion_controller.inspector_page == .companion and area.w > 0.0 and area.h > 0.0;
    const header_area = main_header_rect;
    const has_header = header_area.w > 0.0 and header_area.h > 0.0;
    if (!has_header and !has_inspector) return null;
    const s = companionScale();
    const companion = &state.companion_controller;
    const empty: palette.Rect = .{ .x = header_area.x, .y = header_area.y };

    var header: palette.Rect = empty;
    var avatar: palette.Rect = empty;
    var name_button: palette.Rect = empty;
    var more_button: palette.Rect = empty;
    var search_button: palette.Rect = empty;
    if (has_header) {
        header = header_area;
        const button = HEADER_BUTTON * s;
        const button_y = header.y + (header.h - button) * 0.5;
        const right_edge = header.x + header.w - main_header_right_reserve - 10.0 * s;
        more_button = .{ .x = @max(right_edge - button, header.x), .y = button_y, .w = button, .h = button };
        search_button = .{ .x = @max(more_button.x - 6.0 * s - button, header.x), .y = button_y, .w = button, .h = button };
        const av_sz = 28.0 * s;
        avatar = .{ .x = header.x + 18.0 * s, .y = header.y + (header.h - av_sz) * 0.5, .w = av_sz, .h = av_sz };
        const text_x = avatar.x + avatar.w + 10.0 * s;
        const row_w = @max(search_button.x - 8.0 * s - text_x, 0.0);
        const name_w = @min(text_measure.textWidth(.ui_bold, 16.0 * s, companion.identity.name.slice()) + 22.0 * s, row_w);
        name_button = .{ .x = text_x - 4.0 * s, .y = header.y + 4.0 * s, .w = name_w + 4.0 * s, .h = 22.0 * s };
    }
    const rail: palette.Rect = if (has_inspector) area else empty;
    const tab_body: palette.Rect = if (has_inspector) .{
        .x = rail.x + RAIL_PAD * s,
        .y = rail.y + 12.0 * s,
        .w = @max(rail.w - RAIL_PAD * 2.0 * s, 0.0),
        .h = @max(rail.h - 24.0 * s, 0.0),
    } else empty;
    return .{
        .window = .{ .w = companion.frame_width, .h = companion.frame_height },
        .dock = empty,
        .dock_bubble = empty,
        .dock_avatar = empty,
        .dock_text = empty,
        .panel = if (has_header) header else rail,
        .header = header,
        .avatar = avatar,
        .name_button = name_button,
        .prev_button = empty,
        .next_button = empty,
        .new_button = empty,
        .schedules_button = empty,
        .expand_button = empty,
        .live_button = empty,
        .search_button = search_button,
        .close_button = empty,
        .inbox = empty,
        .crew = empty,
        .crew_column = rail,
        .conversation = empty,
        .schedules = if (has_inspector and companion.full_tab == .routines) routinesListRect(state, tab_body, s) else empty,
        .approval = empty,
        .error_strip = empty,
        .recap = empty,
        .footer = .{ .x = rail.x, .y = rail.y + rail.h, .w = rail.w },
        .full = true,
        .scope_button = empty,
        .brain_button = empty,
        .budget_meter = empty,
        .more_button = more_button,
        .right_panel = rail,
        .tabs = @as([FULL_TAB_COUNT]palette.Rect, @splat(.{})),
        .tab_body = tab_body,
    };
}

/// Main-view hits under the dock or sidecar (registered first, so those win).
fn registerMainViewHits(state: *runtime.AppState, geometry: Geometry) void {
    const companion = &state.companion_controller;
    companion.addHit(geometry.header, .body);
    companion.addHit(geometry.right_panel, .body);
    companion.addHit(geometry.name_button, .companion_menu);
    companion.addHit(geometry.avatar, .companion_menu);
    if (geometry.search_button.w > 0.0) companion.addHit(geometry.search_button, .search_toggle);
    registerFullViewHits(state, geometry);
    if (routinesTabShown(state, geometry)) registerScheduleHits(state, geometry);
}

/// Main-view popovers (scope, ⋯, brain, companion switcher) while the
/// sidecar is closed; they anchor to the main header.
fn registerMainViewMenuHits(state: *runtime.AppState, geometry: Geometry) void {
    switch (state.companion_controller.menu) {
        .scope => registerScopeMenuHits(state, geometry),
        .more => registerMoreMenuHits(state, geometry),
        .brain => registerBrainMenuHits(state, geometry),
        .companions => registerCompanionMenuHits(state, geometry),
        else => {},
    }
}

// Main view chrome: single 56px header in the center pane, plus the companion
// tab body in the right inspector when open on `.companion`.
fn renderMainView(state: *runtime.AppState, geometry: Geometry) void {
    const s = companionScale();
    if (geometry.header.w > 0.0 and geometry.header.h > 0.0) {
        queueRect(state, geometry.header, color(theme.background()));
        renderHeader(state, geometry);
    }
    if (geometry.right_panel.w > 0.0) {
        const side_panel = @import("side_panel.zig");
        const prev_body_z: ?i32 = if (side_panel.isSlideOverActive()) state.palette_overlay_batch.setZIndex(side_panel.SLIDE_OVER_Z + 3) else null;
        defer if (prev_body_z) |z| state.palette_overlay_batch.restoreZIndex(z);
        queueRect(state, geometry.right_panel, color(surface()));
        renderRightPanel(state, geometry);
    }
    renderMainFocusRing(state);
    _ = s;
    if (state.companion_controller.visibility == .sidecar_open) return;
    switch (state.companion_controller.menu) {
        .scope => renderScopeMenu(state, geometry),
        .more => renderMoreMenu(state, geometry),
        .brain => renderBrainMenu(state, geometry),
        .companions => renderCompanionMenu(state, geometry),
        else => {},
    }
}

// ---- main view (R2.2) -----------------------------------------------------------
//
// The expanded panel is the companion's main view: a tall header (big
// avatar, name with a ★ lead pill, "Working in N workspaces · <Look> look",
// then the scope pill, brain, budget meter, and "⋯") and, when wide
// enough, a right panel with Needs you · Activity · Crew · Routines ·
// Memory · ⚙︎ tabs beside the conversation.

fn sharedOwner(state: *runtime.AppState) ?needs_view.Owner {
    if (!state.isCompanionEnabled()) return null;
    const owner = state.companion_roster.activeConst() orelse return null;
    if (owner.is_remote) {
        // Its machine's own abilities decide; an old one keeps the plain note.
        const host = state.remote_companion_sync.needs.host(owner.profile_id.slice()) orelse return null;
        return if (host.needs_loaded or host.questions_loaded) companionOwner(owner) else null;
    }
    return if (daemon_features.current().questions) companionOwner(owner) else null;
}

fn companionOwner(entry: *const companion_roster.Companion) needs_view.Owner {
    return .{ .id = entry.id.slice(), .profile = if (entry.is_remote) entry.profile_id.slice() else null };
}

pub fn sharedTabShown(state: *runtime.AppState) bool {
    if (state.companion_controller.full_tab != .needs_you or sharedOwner(state) == null) return false;
    if (state.companionMainViewActive() and state.isSidePanelOpen() and state.companion_controller.inspector_page == .companion) return true;
    const panel = &state.companion_controller;
    return panel.visibility == .sidecar_open and panel.expanded and computeGeometry(state, panel.frame_width, panel.frame_height).right_panel.w > 0;
}

fn routinesTabShown(state: *const runtime.AppState, geometry: Geometry) bool {
    return geometry.right_panel.w > 0.0 and state.companion_controller.full_tab == .routines;
}

/// Hits and keyboard stops for the full header controls, the tab strip
/// (one stop; arrows switch tabs), and the active tab.
fn registerFullViewHits(state: *runtime.AppState, geometry: Geometry) void {
    const companion = &state.companion_controller;
    companion.main_stop_count = 0;
    if (state.companionMainViewActive()) addTabHit(companion, geometry.name_button, .companion_menu, 0);
    addTabHit(companion, geometry.scope_button, .full_scope, 0);
    addTabHit(companion, geometry.brain_button, .brain_menu, 0);
    addTabHit(companion, geometry.more_button, .full_more, 0);
    if (geometry.right_panel.w <= 0.0) return;
    for (geometry.tabs, 0..) |rect, index| companion.addIndexedHit(rect, .full_tab, index);
    addMainStop(companion, geometry.tabs[@backingInt(companion.full_tab)], .full_tab, 0);
    if (companion.full_tab == .needs_you and sharedOwner(state) != null) return;
    const layout = fullTabLayout(state, geometry);
    switch (companion.full_tab) {
        .needs_you, .routines => {
            for (0..layout.card_count) |card| {
                for (layout.card_buttons[card][0..layout.card_button_count[card]], 0..) |rect, choice| addTabHit(companion, rect, .card_action, card * 4 + choice);
            }
            for (layout.rows[0..layout.row_count], 0..) |rect, index| companion.addIndexedHit(rect, .inbox_open, index);
            if (layout.deny.w > 0.0) {
                companion.addHit(layout.deny, .deny);
                companion.addHit(layout.approve, .approve);
            }
        },
        .crew => {
            for (layout.rows[0..layout.row_count], layout.row_ref[0..layout.row_count]) |rect, ref| addTabHit(companion, rect, .crew_open, ref);
            addTabHit(companion, layout.next_stop, .next_stop, layout.next_schedule);
            addTabHit(companion, layout.next_redirect, .next_redirect, layout.next_schedule);
        },
        .settings => {
            addTabHit(companion, layout.button, .menu_edit, 0);
            addTabHit(companion, layout.budget_dec, .budget_step, 0);
            addTabHit(companion, layout.budget_inc, .budget_step, 1);
            addTabHit(companion, layout.freely, .routines_freely, 0);
        },
        .memory => memory_panel.registerHits(state, geometry.tab_body),
        .skills => skills_panel.registerHits(state, geometry.tab_body),
        .rules => rules_panel.registerHits(state, geometry.tab_body),
        .decisions => delegations_panel.registerHits(state, geometry.tab_body),
        .files => files_panel.registerHits(state, geometry.tab_body),
        .activity => {},
    }
}

fn addMainStop(companion: *controller, rect: palette.Rect, action: controller.HitAction, index: usize) void {
    if (companion.main_stop_count >= companion.main_stops.len or rect.w <= 0.0 or rect.h <= 0.0) return;
    companion.main_stops[companion.main_stop_count] = .{ .action = action, .index = index, .rect = rect };
    companion.main_stop_count += 1;
}

fn mainFocusStop(companion: *const controller) ?controller.SheetStop {
    const focus = companion.main_focus orelse return null;
    for (companion.main_stops[0..companion.main_stop_count]) |stop| {
        if (stop.action == focus.action and stop.index == focus.index) return stop;
    }
    return null;
}

/// Main view keys: F6 enters (first stop), Tab / Shift+Tab move, arrows
/// switch tabs on the tab strip, Enter/Space activate, Escape leaves.
pub fn handleMainViewKeyDown(state: *runtime.AppState, event: *const palette.event.KeyEvent) bool {
    if (!state.isCompanionEnabled() or !event.down) return false;
    const companion = &state.companion_controller;
    if (companion.menu != .none or needs_view.isOpen()) return false;
    if (needs_view.tabFocused()) return needs_view.handleKeyDown(state, event);
    if (companion.main_stop_count == 0) return false;
    if (event.mod.primary() or event.mod.alt) return false;
    const active_surface = state.companionMainViewActive() or companion.visibility == .sidecar_open;
    if (!active_surface) return false;
    if (companion.visibility == .sidecar_open and companion.crew_strip_open) {
        if (event.key == .escape) {
            companion.crew_strip_open = false;
            if (companion.main_focus) |focus| {
                if (focus.action == .crew_open) {
                    companion.main_focus = for (companion.main_stops[0..companion.main_stop_count]) |stop| {
                        if (stop.action == .crew_strip_toggle) break stop;
                    } else null;
                    if (companion.main_focus == null) companion.main_focus_visible = false;
                }
            }
            refreshAfterKey(state);
            return true;
        }
        if (companion.main_focus == null) {
            switch (event.key) {
                .up, .down, .home, .end => {
                    const target = moveCrewStripPopoverFocus(companion, event.key);
                    if (target) |stop| {
                        companion.main_focus = stop;
                        companion.main_focus_visible = true;
                        state.blurPaletteComposer();
                        state.blurCompanionComposer();
                        refreshAfterKey(state);
                        return true;
                    }
                    return false;
                },
                .tab => {
                    companion.crew_strip_open = false;
                    refreshAfterKey(state);
                    return false;
                },
                else => return false,
            }
        }
    }
    if (companion.main_focus == null) {
        // F6 while a button of the chat has the keyboard leaves it.
        if (companion_chat_bits.keyboardFocus() != null and !state.composer_controller.focused) return false;
        if (event.key != .f6 or event.mod.shift) return false;
        companion.main_focus = companion.main_stops[0];
        companion.main_focus_visible = true;
        state.blurPaletteComposer();
        state.blurCompanionComposer();
        state.markDirty();
        return true;
    }
    const current = for (companion.main_stops[0..companion.main_stop_count], 0..) |stop, position| {
        if (stop.action == companion.main_focus.?.action and stop.index == companion.main_focus.?.index) break position;
    } else 0;
    switch (event.key) {
        .tab => {
            const count = companion.main_stop_count;
            if ((if (event.mod.shift) current == 0 else current + 1 == count) and needs_view.focusTab(state, event.mod.shift)) return true;
            if ((if (event.mod.shift) current == 0 else current + 1 == count) and companion.visibility != .sidecar_open and
                state.companionMainViewActive() and companion_chat_bits.enterFromHeader(state, event.mod.shift))
            {
                companion.main_focus = null;
                companion.main_focus_visible = false;
                return true;
            }
            const next = if (event.mod.shift) (current + count - 1) % count else (current + 1) % count;
            companion.main_focus = companion.main_stops[next];
            if (companion.full_tab == .rules and rules_panel.isControl(companion.main_stops[next].action)) {
                const main = mainViewGeometry(state) orelse computeGeometry(state, companion.frame_width, companion.frame_height);
                rules_panel.revealFocus(companion.main_stops[next].rect, main.tab_body);
            }
            revealTabFocus(state);
        },
        .escape => if (companion.full_tab == .skills and skills_panel.isControl(companion.main_focus.?.action) and skills_panel.escape(state)) {
            // One layer closed: a question, the editor, or the open skill.
        } else if (delegations_panel.isControl(companion.main_focus.?.action) and delegations_panel.escape(state)) {
            // Likewise: the armed Delete, or the rename.
        } else if (rules_panel.isControl(companion.main_focus.?.action) and rules_panel.cancelEditorFromKeyboard(state)) {
            // R9: Escape closes the rule editor first; focus returns to the tab strip.
            companion.main_focus = for (companion.main_stops[0..companion.main_stop_count]) |stop| {
                if (stop.action == .full_tab) break stop;
            } else null;
        } else {
            companion.main_focus = null;
            companion.main_focus_visible = false;
            state.markDirty();
            return true;
        },
        .f6 => {
            companion.main_focus = null;
            companion.main_focus_visible = false;
            state.markDirty();
            return true;
        },
        // R9: the chat picker's rows are one stop; Up/Down choose.
        // Sidecar crew strip popover: Up/Down/Home/End move between crew rows.
        .up, .down, .home, .end => {
            if (companion.visibility == .sidecar_open and companion.crew_strip_open) {
                if (moveCrewStripPopoverFocus(companion, event.key)) |stop| {
                    companion.main_focus = stop;
                    companion.main_focus_visible = true;
                    refreshAfterKey(state);
                    return true;
                }
            }
            if (event.key == .home or event.key == .end) return true;
            if (companion.main_focus.?.action == .skill_row) {
                skills_panel.moveRow(state, event.key == .down);
                revealTabFocus(state);
                refreshAfterKey(state);
                companion.main_focus_visible = true;
                return true;
            }
            if (companion.main_focus.?.action == .shared_file_row) {
                files_panel.moveRow(state, inspectorTabBody(state), event.key == .down);
                revealTabFocus(state);
                refreshAfterKey(state);
                companion.main_focus_visible = true;
                return true;
            }
            if (companion.main_focus.?.action != .rule_pick) return true;
            rules_panel.movePick(state, event.key == .down);
        },
        .left, .right => {
            const focus = companion.main_focus.?;
            if (focus.action == .rule_scope) {
                rules_panel.moveScope(state, event.key == .right);
            } else if (focus.action == .shared_file_filter) {
                files_panel.moveFilter(event.key == .right);
            } else if (focus.action == .rule_pick) {
                rules_panel.movePick(state, event.key == .right);
            } else {
                if (focus.action != .full_tab) return true;
                const tabs = std.enums.values(controller.FullTab).len;
                var tab: usize = @backingInt(companion.full_tab);
                for (0..tabs) |_| {
                    tab = if (event.key == .right) (tab + 1) % tabs else (tab + tabs - 1) % tabs;
                    if (fullTabShown(@fromBackingInt(@intCast(tab)))) break;
                }
                companion.full_tab = @fromBackingInt(@intCast(tab));
                state.requestCompanionReads();
            }
        },
        .@"return", .kp_enter, .space => {
            const focus = companion.main_focus.?;
            runMainAction(state, focus.action, focus.index);
        },
        else => return true,
    }
    companion.main_focus_visible = true;
    refreshAfterKey(state);
    return true;
}

/// Tab past the buttons of a companion's own chat: the header's first stop, or
/// its last with `last`. False elsewhere.
pub fn focusMainStop(state: *runtime.AppState, last: bool) bool {
    const companion = &state.companion_controller;
    if (!state.isCompanionEnabled() or companion.visibility == .sidecar_open or companion.main_stop_count == 0 or !state.companionMainViewActive()) return false;
    companion.main_focus = companion.main_stops[if (last) companion.main_stop_count - 1 else 0];
    companion.main_focus_visible = true;
    refreshAfterKey(state);
    return true;
}

/// Scrolls the focused skill or file into view.
fn revealTabFocus(state: *runtime.AppState) void {
    const focus = state.companion_controller.main_focus orelse return;
    if (focus.action == .skill_row) skills_panel.revealFocus(focus.rect, inspectorTabBody(state));
    if (delegations_panel.isControl(focus.action)) delegations_panel.revealFocus(focus.rect, inspectorTabBody(state));
    if (files_panel.isControl(focus.action)) files_panel.revealFocus(state, inspectorTabBody(state), focus.action, focus.rect);
}

fn refreshAfterKey(state: *runtime.AppState) void {
    const companion = &state.companion_controller;
    registerHits(state, computeGeometry(state, companion.frame_width, companion.frame_height));
    state.markDirty();
}

/// What Enter/Space does on a main-view stop (the same as a click).
fn runMainAction(state: *runtime.AppState, action: controller.HitAction, index: usize) void {
    const companion = &state.companion_controller;
    switch (action) {
        .full_scope => {
            state.prepareCompanionScopeMenu();
            companion.openMenu(.scope);
        },
        .full_more => companion.openMenu(.more),
        .skill_use => {
            companion.main_focus = null;
            companion.main_focus_visible = false;
            openSkillItem(state, index);
        },
        .exchange => toggleExchangeItem(state, index),
        .live_status => companion.live_details_open = !companion.live_details_open,
        .brain_menu => companion.openMenu(.brain),
        .card_action => handleCardAction(state, index / 4, @intCast(index % 4)),
        .crew_strip_toggle => companion.crew_strip_open = !companion.crew_strip_open,
        .crew_open => {
            companion.crew_strip_open = false;
            companion.noteCrewOpened(index);
            state.openCompanionChatRow(false, index);
        },
        .menu_edit => openEditSheet(state),
        .budget_step => state.stepActiveCompanionBudget(index == 1),
        .routines_freely => state.toggleActiveCompanionRoutinesFreely(),
        .next_stop => if (companion.handleScheduleAction(.schedule_toggle, index)) |intent| {
            _ = state.companion_schedules.submit(intent);
        },
        .next_redirect => {
            companion.full_tab = .routines;
            if (companion.handleScheduleAction(.schedule_expand, index)) |intent| _ = state.companion_schedules.submit(intent);
        },
        .memory_file, .memory_save, .memory_text => memory_panel.activate(state, action, index),
        .skill_row, .skill_control, .skill_text => skills_panel.activate(state, action, index),
        .shared_file_row, .shared_file_retry => files_panel.activate(state, action, index),
        .decision_control, .decision_field => delegations_panel.activate(state, action, index),
        // Scope chips are one stop; arrows pick, Enter/Space do nothing more.
        .rule_scope => {},
        .rule_control, .rule_field => rules_panel.activate(state, action, index),
        // The picker's rows are one stop: Enter/Space pick the highlighted chat.
        .rule_pick => rules_panel.pickHighlighted(state),
        else => {},
    }
}

/// Keyboard focus ring for the main view's focused stop.
fn renderMainFocusRing(state: *runtime.AppState) void {
    const companion = &state.companion_controller;
    if (!companion.main_focus_visible or companion.menu != .none) return;
    const stop = mainFocusStop(companion) orelse return;
    renderFocusRing(state, stop.rect, @min(stop.rect.h * 0.5, 8.0 * companionScale()));
}

/// A right-panel control: its hit and a main-view keyboard stop.
fn addTabHit(companion: *controller, rect: palette.Rect, action: controller.HitAction, index: usize) void {
    if (rect.w <= 0.0 or rect.h <= 0.0) return;
    companion.addIndexedHit(rect, action, index);
    addMainStop(companion, rect, action, index);
}

const MAX_TAB_ROWS: usize = controller.MAX_INBOX + controller.MAX_CREW;
const MAX_CARD_BUTTONS: usize = 3;

/// Button labels for a needs-you card (R2.2): routine proposals Approve /
/// Deny, workspace requests Allow once / Add to <Name>'s workspaces / Deny,
/// budget Extend +10, approvals and blocked crew Open.
fn cardButtons(state: *runtime.AppState, card: *const controller.NeedsCard, out: *[MAX_CARD_BUTTONS][]const u8) []const []const u8 {
    const name = state.companion_controller.identity.name.slice();
    const count: usize = switch (card.kind) {
        .routine_proposal => blk: {
            out[0] = "Approve";
            out[1] = "Deny";
            break :blk 2;
        },
        .workspace_request => blk: {
            out[0] = "Allow once";
            out[1] = framePrint(state, "Add to {s}'s workspaces", .{name});
            out[2] = "Deny";
            break :blk 3;
        },
        .budget => blk: {
            out[0] = "Extend +10 today";
            break :blk 1;
        },
        .approval => blk: {
            if (card.turn_id.slice().len == 0) {
                out[0] = "View details";
                break :blk 1;
            }
            // Cut: the first button opens it, see `resolveCompanionCard`.
            out[0] = if (card.cut) "View details" else "Approve";
            out[1] = "Deny";
            out[2] = "View details";
            break :blk if (card.cut) 2 else 3;
        },
        .blocked => blk: {
            out[0] = "View details";
            out[1] = "Dismiss";
            break :blk 2;
        },
        .self_change => blk: {
            out[0] = "Approve";
            out[1] = "Deny";
            break :blk 2;
        },
        .decision => blk: {
            out[0] = "View details";
            out[1] = "Snooze";
            out[2] = "Dismiss";
            break :blk 3;
        },
        .other => 0,
    };
    return out[0..count];
}

/// Positions inside the active tab body; one function for hits and drawing.
const FullTabLayout = struct {
    rows: [MAX_TAB_ROWS]palette.Rect = undefined,
    /// Crew rows: index into `crew`. Needs-you rows: index into `inbox`.
    row_ref: [MAX_TAB_ROWS]usize = undefined,
    /// Crew group captions (workspace) placed before a row; null otherwise.
    caption_before: [MAX_TAB_ROWS]?palette.Rect = undefined,
    row_count: usize = 0,
    approval: palette.Rect = .{},
    approve: palette.Rect = .{},
    deny: palette.Rect = .{},
    /// ⚙︎ tab: "Edit <Name>…".
    button: palette.Rect = .{},
    /// Needs-you cards (index into `cards`) and their buttons.
    card_rects: [controller.MAX_CARDS]palette.Rect = undefined,
    card_buttons: [controller.MAX_CARDS][MAX_CARD_BUTTONS]palette.Rect = undefined,
    card_button_count: [controller.MAX_CARDS]usize = undefined,
    card_count: usize = 0,
    /// ⚙︎: budget − / + and the routines-freely switch.
    budget_dec: palette.Rect = .{},
    budget_inc: palette.Rect = .{},
    freely: palette.Rect = .{},
    /// Crew: NEXT UP card (the next routine) and its buttons.
    next_card: palette.Rect = .{},
    next_stop: palette.Rect = .{},
    next_redirect: palette.Rect = .{},
    next_schedule: usize = 0,
};

const MAX_CARD_BODY_LINES: usize = 3;

const WrappedCardLines = struct {
    lines: [MAX_CARD_BODY_LINES][]const u8 = @as([MAX_CARD_BODY_LINES][]const u8, @splat("")),
    count: usize = 0,
};

/// Wraps a Needs-you card summary/command across up to 3 lines using measured
/// widths so approval commands and failure details stay legible even inside a
/// narrow slide-over drawer.
fn wrapCardLines(text: []const u8, role: palette.FontRole, font_size: f32, max_w: f32) WrappedCardLines {
    var out: WrappedCardLines = .{};
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    if (trimmed.len == 0 or max_w <= 8.0) return out;
    var rest = trimmed;
    while (rest.len > 0 and out.count < MAX_CARD_BODY_LINES) {
        rest = std.mem.trimStart(u8, rest, " \t");
        if (rest.len == 0) break;
        if (out.count == MAX_CARD_BODY_LINES - 1 or text_measure.textWidth(role, font_size, rest) <= max_w) {
            out.lines[out.count] = rest;
            out.count += 1;
            break;
        }
        var end: usize = 0;
        var last_break: usize = 0;
        while (end < rest.len) {
            const cp_len = std.unicode.utf8ByteSequenceLength(rest[end]) catch 1;
            const next = @min(end + cp_len, rest.len);
            if (text_measure.textWidth(role, font_size, rest[0..next]) > max_w) break;
            if (rest[end] == ' ' or rest[end] == '/' or rest[end] == '-' or rest[end] == '_') last_break = next;
            end = next;
        }
        if (end == 0) {
            const cp_len = std.unicode.utf8ByteSequenceLength(rest[0]) catch 1;
            end = @min(cp_len, rest.len);
        }
        const split = if (last_break > 0 and last_break < end) last_break else end;
        out.lines[out.count] = std.mem.trimEnd(u8, rest[0..split], " \t");
        out.count += 1;
        rest = rest[split..];
    }
    return out;
}

fn needsCardBodyMetrics(card: *const controller.NeedsCard, card_w: f32, s: f32) struct {
    role: palette.FontRole,
    font_size: f32,
    line_h: f32,
    box_pad_y: f32,
    lines: WrappedCardLines,
    body_h: f32,
    base_card_h: f32,
} {
    const is_cmd = card.kind == .approval;
    const role: palette.FontRole = if (is_cmd) .mono else .ui;
    const font_size = (if (is_cmd) @as(f32, 12.0) else @as(f32, 12.5)) * s;
    const line_h = 17.5 * s;
    const pad_x = 14.0 * s;
    const box_pad_x = if (is_cmd) 8.0 * s else 0.0;
    const box_pad_y = if (is_cmd) 6.0 * s else 0.0;
    const avail_w = @max(card_w - pad_x * 2.0 - box_pad_x * 2.0, 40.0 * s);
    const body_src = if (card.summary.slice().len > 0) card.summary.slice() else card.title.slice();
    const lines = wrapCardLines(body_src, role, font_size, avail_w);
    const line_count = @max(lines.count, 1);
    const body_h = @as(f32, @floatFromInt(line_count)) * line_h + box_pad_y * 2.0;
    // Top padding (12) + header badge/title row (20) + gap (8) + body + gap (10) + button (28) + bottom pad (12).
    const base_card_h = 12.0 * s + 20.0 * s + 8.0 * s + body_h + 10.0 * s + 28.0 * s + 12.0 * s;
    return .{
        .role = role,
        .font_size = font_size,
        .line_h = line_h,
        .box_pad_y = box_pad_y,
        .lines = lines,
        .body_h = body_h,
        .base_card_h = base_card_h,
    };
}

/// Lays out needs-you cards from `start_y`, keeping those `keep` accepts.
fn layoutCards(state: *runtime.AppState, layout: *FullTabLayout, body: palette.Rect, start_y: f32, comptime keep: fn (controller.CardKind) bool) f32 {
    const s = companionScale();
    const companion = &state.companion_controller;
    const bottom = body.y + body.h;
    const s_btn = 28.0 * s;
    var y = start_y;
    layout.card_count = companion.card_count;
    for (companion.cards[0..companion.card_count], 0..) |*card, index| {
        layout.card_rects[index] = .{};
        layout.card_button_count[index] = 0;
        if (!keep(card.kind) or card.kind == .budget) continue;
        const m = needsCardBodyMetrics(card, body.w, s);
        const rect: palette.Rect = .{ .x = body.x, .y = y, .w = body.w, .h = m.base_card_h };
        if (rect.y + rect.h > bottom) continue;
        layout.card_rects[index] = rect;
        var labels: [MAX_CARD_BUTTONS][]const u8 = undefined;
        const buttons = cardButtons(state, card, &labels);
        var bx = rect.x + 14.0 * s;
        var by = rect.y + rect.h - s_btn - 12.0 * s;
        for (buttons, 0..) |label, b| {
            const w = @min(text_measure.textWidth(.ui_bold, 12.0 * s, label) + 20.0 * s, rect.w - 28.0 * s);
            if (bx + w > rect.x + rect.w - 14.0 * s and bx > rect.x + 14.0 * s) {
                bx = rect.x + 14.0 * s;
                by += s_btn + 6.0 * s;
                layout.card_rects[index].h += s_btn + 6.0 * s;
            }
            layout.card_buttons[index][b] = .{ .x = bx, .y = by, .w = w, .h = s_btn };
            bx += w + 6.0 * s;
        }
        layout.card_button_count[index] = buttons.len;
        y += layout.card_rects[index].h + ROW_GAP * s;
    }
    return y;
}

fn anyCard(_: controller.CardKind) bool {
    return true;
}

fn proposalCard(kind: controller.CardKind) bool {
    return kind == .routine_proposal;
}

fn routineProposalCardHeight(card: *const controller.NeedsCard, card_w: f32, s: f32) f32 {
    const m = needsCardBodyMetrics(card, card_w, s);
    var card_h = m.base_card_h;
    const s_btn = 28.0 * s;
    var bx = 14.0 * s;
    for ([_][]const u8{ "Approve", "Deny" }) |label| {
        const w = @min(text_measure.textWidth(.ui_bold, 12.0 * s, label) + 20.0 * s, card_w - 28.0 * s);
        if (bx + w > card_w - 14.0 * s and bx > 14.0 * s) {
            bx = 14.0 * s;
            card_h += s_btn + 6.0 * s;
        }
        bx += w + 6.0 * s;
    }
    return card_h;
}

/// Height the Routines tab's proposals take above the schedules list.
fn routineProposalsHeight(state: *const runtime.AppState, tab_body: palette.Rect, s: f32) f32 {
    const companion = &state.companion_controller;
    const bottom = tab_body.y + tab_body.h;
    var y = tab_body.y;
    var laid_out: usize = 0;
    for (companion.cards[0..companion.card_count]) |*card| {
        if (card.kind != .routine_proposal) continue;
        const m = needsCardBodyMetrics(card, tab_body.w, s);
        if (y + m.base_card_h > bottom) continue;
        y += routineProposalCardHeight(card, tab_body.w, s) + ROW_GAP * s;
        laid_out += 1;
    }
    return if (laid_out == 0) 0.0 else (y - tab_body.y) + 4.0 * s;
}

/// The Routines tab's schedules list, below any routine proposals.
fn routinesListRect(state: *const runtime.AppState, tab_body: palette.Rect, s: f32) palette.Rect {
    const top = @min(routineProposalsHeight(state, tab_body, s), tab_body.h);
    return .{ .x = tab_body.x, .y = tab_body.y + top, .w = tab_body.w, .h = tab_body.h - top };
}

/// The enabled schedule that runs next (NEXT UP), if any.
fn nextRoutine(state: *const runtime.AppState) ?usize {
    const companion = &state.companion_controller;
    var best: ?usize = null;
    for (companion.schedules[0..companion.schedule_count], 0..) |*row, index| {
        if (!row.enabled) continue;
        const next = row.next_run_ms orelse continue;
        if (best == null or next < companion.schedules[best.?].next_run_ms.?) best = index;
    }
    return best;
}

fn fullTabLayout(state: *runtime.AppState, geometry: Geometry) FullTabLayout {
    const s = companionScale();
    const companion = &state.companion_controller;
    const body = geometry.tab_body;
    var layout: FullTabLayout = .{};
    var y = body.y;
    const bottom = body.y + body.h;
    switch (companion.full_tab) {
        .needs_you => {
            y = layoutCards(state, &layout, body, y, anyCard);
            if (companion.presentation.has_approval) {
                layout.approval = .{ .x = body.x, .y = y, .w = body.w, .h = APPROVAL_HEIGHT * s };
                const buttons = approvalButtons(layout.approval);
                layout.deny = buttons[0];
                layout.approve = buttons[1];
                y += layout.approval.h + ROW_GAP * s;
            }
            for (0..companion.inbox_count) |index| {
                const rect: palette.Rect = .{ .x = body.x, .y = y, .w = body.w, .h = INBOX_ROW_HEIGHT * s };
                if (rect.y + rect.h > bottom) break;
                layout.rows[layout.row_count] = rect;
                layout.row_ref[layout.row_count] = index;
                layout.caption_before[layout.row_count] = null;
                layout.row_count += 1;
                y += rect.h + ROW_GAP * s;
            }
        },
        .crew => {
            // CREW BY WORKSPACE: rows grouped under their workspace, or under
            // their machine when that is another one.
            if (companion.crew_count > 0) y += 24.0 * s;
            var placed = @as([controller.MAX_CREW]bool, @splat(false));
            for (0..companion.crew_count) |first| {
                if (placed[first]) continue;
                var caption: ?palette.Rect = .{ .x = body.x, .y = y, .w = body.w, .h = 20.0 * s };
                y += 22.0 * s;
                for (first..companion.crew_count) |index| {
                    if (placed[index] or !samePlace(&companion.crew[index], &companion.crew[first])) continue;
                    placed[index] = true;
                    const rect: palette.Rect = .{ .x = body.x, .y = y, .w = body.w, .h = CREW_LINE_HEIGHT * s };
                    if (rect.y + rect.h > bottom or layout.row_count == layout.rows.len) return layout;
                    layout.rows[layout.row_count] = rect;
                    layout.row_ref[layout.row_count] = index;
                    layout.caption_before[layout.row_count] = caption;
                    caption = null;
                    layout.row_count += 1;
                    y += rect.h + CREW_LINE_GAP * s;
                }
                y += 6.0 * s;
            }
        },
        .settings => {
            layout.button = .{ .x = body.x, .y = body.y + 64.0 * s, .w = body.w, .h = 32.0 * s };
            const row_y = layout.button.y + layout.button.h + 18.0 * s;
            layout.freely = .{ .x = body.x, .y = row_y, .w = body.w, .h = 30.0 * s };
        },
        .routines => {
            _ = layoutCards(state, &layout, body, body.y, proposalCard);
        },
        .activity, .files, .memory, .skills, .rules, .decisions => {},
    }
    if (companion.full_tab == .crew) if (nextRoutine(state)) |schedule| {
        const card_h = 96.0 * s;
        const card_y = @max(y + 18.0 * s, body.y + 22.0 * s);
        if (card_y + card_h <= bottom) {
            layout.next_card = .{ .x = body.x, .y = card_y, .w = body.w, .h = card_h };
            layout.next_schedule = schedule;
            layout.next_stop = .{ .x = body.x + 10.0 * s, .y = card_y + card_h - 36.0 * s, .w = 64.0 * s, .h = 26.0 * s };
            layout.next_redirect = .{ .x = layout.next_stop.x + layout.next_stop.w + 6.0 * s, .y = layout.next_stop.y, .w = 96.0 * s, .h = 26.0 * s };
        }
    };
    return layout;
}

/// Crew rows that share a group: one machine, or one local workspace.
fn samePlace(a: *const controller.ChatRow, b: *const controller.ChatRow) bool {
    if (!std.mem.eql(u8, a.host_runtime_id.slice(), b.host_runtime_id.slice()) or !std.mem.eql(u8, a.host_label.slice(), b.host_label.slice())) return false;
    return a.host_label.slice().len > 0 or std.mem.eql(u8, a.workspace_id.slice(), b.workspace_id.slice());
}

fn crewPlaceLabel(state: *runtime.AppState, row: *const controller.ChatRow) []const u8 {
    const host = row.host_label.slice();
    return if (host.len > 0) host else workspaceLabel(state, row.workspace_id.slice());
}

/// Workspace label for a crew group caption.
fn workspaceLabel(state: *runtime.AppState, workspace_id: []const u8) []const u8 {
    for (state.project_controller.projects.items) |*project| {
        if (std.mem.eql(u8, project.id, workspace_id)) return project.label;
    }
    return workspace_id;
}

// Full header: big avatar (drawn by `renderHeader`), name + ★, subtitle, and
// the scope pill, brain button, budget meter, and "⋯".
fn renderFullHeader(state: *runtime.AppState, geometry: Geometry) void {
    const s = companionScale();
    const chrome = theme.companionChrome();
    const header = geometry.header;
    const identity = &state.companion_controller.identity;
    const active = state.companion_roster.activeConst();
    const name_rect = geometry.name_button;
    const compact_main = state.companionMainViewActive();
    const name_font = if (compact_main) 16.0 * s else 19.0 * s;
    const name_w = @max(name_rect.w - 22.0 * s, 0.0);
    const name = truncatedText(state, .ui_bold, name_font, name_w, identity.name.slice());
    queueBoldText(state, .{ .x = name_rect.x + 4.0 * s, .y = name_rect.y + 1.0 * s, .w = name_w, .h = if (compact_main) 21.0 * s else 24.0 * s }, name, color(chrome.text), name_font, header);
    var x = name_rect.x + 4.0 * s + @min(text_measure.textWidth(.ui_bold, name_font, name), name_w) + 6.0 * s;
    queueChevronDown(state, .{ .x = x, .y = name_rect.y + (name_rect.h - 12.0 * s) * 0.5, .w = 12.0 * s, .h = 12.0 * s }, color(chrome.text_muted), header);
    x += 18.0 * s;
    if (active != null and active.?.lead) {
        const pill_w = text_measure.textWidth(.ui_bold, 11.0 * s, "★ lead") + 14.0 * s;
        const pill: palette.Rect = .{ .x = x, .y = name_rect.y + (name_rect.h - 18.0 * s) * 0.5, .w = pill_w, .h = 18.0 * s };
        queuePanel(state, pill, color(opaqueOver(surface(), theme.withAlpha(chrome.warning, 40))), color(theme.withAlpha(chrome.warning, 140)), 9.0 * s, 1.0 * s);
        queueCenteredText(state, pill, "★ lead", color(chrome.warning), 11.0 * s, .ui_bold, header);
    }
    const workspaces = crewWorkspaceCount(&state.companion_controller);
    const subtitle = if (active != null and active.?.setup_pending)
        // R5: first-run onboarding is still open.
        framePrint(state, "Setting up · {s} is getting to know you", .{identity.name.slice()})
    else if (workspaces == 0)
        "Idle"
    else if (workspaces == 1)
        "Working in 1 workspace"
    else
        framePrint(state, "Working in {d} workspaces", .{workspaces});
    const controls_left = if (geometry.scope_button.w > 0.0) geometry.scope_button.x else geometry.more_button.x;
    const sub_w = @max(controls_left - name_rect.x - 12.0 * s, 0.0);
    const sub_font = if (compact_main) 11.5 * s else 12.0 * s;
    const sub_y = if (compact_main) name_rect.y + name_rect.h + 1.0 * s else name_rect.y + name_rect.h + 4.0 * s;
    queueText(state, .{ .x = name_rect.x + 4.0 * s, .y = sub_y, .w = sub_w, .h = 16.0 * s }, truncatedText(state, .ui, sub_font, sub_w, subtitle), color(chrome.text_muted), sub_font, header);

    renderHeaderPill(state, geometry.scope_button, framePrint(state, "{s} ▾", .{scopeLabel(state)}), state.companion_controller.menu == .scope);
    renderHeaderPill(state, geometry.brain_button, framePrint(state, "{s} ▾", .{truncatedText(state, .ui_bold, 12.0 * s, geometry.brain_button.w - 34.0 * s, brainLabel(state))}), state.companion_controller.menu == .brain);
    if (compact_main) {
        renderHeaderIconButton(state, geometry.search_button, "\u{ea6d}");
        renderHeaderIconButton(state, geometry.more_button, "\u{EA7C}");
    } else renderHeaderButton(state, geometry.more_button, "⋯");

    renderHeaderIconButton(state, geometry.expand_button, NF_MD_ARROW_COLLAPSE);
    renderLiveButton(state, geometry.live_button);
    renderHeaderIconButton(state, geometry.close_button, NF_COD_CHROME_MINIMIZE);
    const header_stroke = theme.ui.hairlineWidth();
    queueRect(state, .{ .x = header.x, .y = @round(header.y + header.h) - header_stroke, .w = header.w, .h = header_stroke }, color(theme.ui.dividerColor()));
}

fn renderHeaderPill(state: *runtime.AppState, rect: palette.Rect, label: []const u8, open: bool) void {
    if (rect.w <= 0.0) return;
    const s = companionScale();
    const chrome = theme.companionChrome();
    const hovered = headerButtonHovered(state, rect);
    queuePanel(state, rect, color(if (open) opaqueOver(surface(), chrome.menu_selected) else headerButtonFill(hovered)), color(if (open) chrome.accent else hairline()), rect.h * 0.5, 1.0 * s);
    queueCenteredText(state, rect, label, color(if (hovered or open) chrome.text else chrome.text_muted), 12.0 * s, .ui_bold, rect);
}

/// "8/20" with a bar: background turns used today against the daily limit.
fn renderBudgetMeter(state: *runtime.AppState, rect: palette.Rect) void {
    if (rect.w <= 0.0) return;
    const s = companionScale();
    const chrome = theme.companionChrome();
    const active = state.companion_roster.activeConst();
    const used: u32 = if (active) |entry| entry.budget_used else 0;
    const limit: u32 = if (active) |entry| (if (entry.budget_limit > 0) entry.budget_limit else 20) else 20;
    const label = framePrint(state, "{d}/{d}", .{ used, limit });
    const label_w = text_measure.textWidth(.ui_bold, 11.5 * s, label);
    queueBoldText(state, .{ .x = rect.x + rect.w - label_w, .y = rect.y + (rect.h - 16.0 * s) * 0.5, .w = label_w + 1.0, .h = 16.0 * s }, label, color(chrome.text_muted), 11.5 * s, rect);
    const bar: palette.Rect = .{ .x = rect.x, .y = rect.y + (rect.h - 4.0 * s) * 0.5, .w = @max(rect.w - label_w - 8.0 * s, 0.0), .h = 4.0 * s };
    queueRoundedRect(state, bar, color(hairline()), 2.0 * s);
    const ratio = std.math.clamp(@as(f32, @floatFromInt(used)) / @as(f32, @floatFromInt(limit)), 0.0, 1.0);
    if (ratio > 0.0) queueRoundedRect(state, .{ .x = bar.x, .y = bar.y, .w = @max(bar.w * ratio, bar.h), .h = bar.h }, color(if (ratio >= 0.8) chrome.warning else chrome.accent), 2.0 * s);
}

// Right panel: tab chips, then the active tab.
fn renderRightPanel(state: *runtime.AppState, geometry: Geometry) void {
    const s = companionScale();
    const chrome = theme.companionChrome();
    const companion = &state.companion_controller;
    const column = geometry.right_panel;
    queueRect(state, .{ .x = column.x, .y = column.y, .w = snappedStroke(1.0 * s), .h = column.h }, color(hairline()));
    if (!state.companionMainViewActive()) {
        // Tab strip: labels with an accent underline on the active tab, a
        // count badge on Needs you, and a hairline under the strip.
        const strip_bottom = fullTabStripBottom(state, column, s);
        queueRect(state, .{ .x = column.x, .y = @round(strip_bottom - snappedStroke(1.0 * s)), .w = column.w, .h = snappedStroke(1.0 * s) }, color(hairline()));
        for (std.enums.values(controller.FullTab), geometry.tabs) |tab, rect| {
            if (rect.w <= 0.0) continue;
            const selected = tab == companion.full_tab;
            const hovered = headerButtonHovered(state, rect);
            if (hovered and !selected) queueRoundedRect(state, .{ .x = rect.x, .y = rect.y + 4.0 * s, .w = rect.w, .h = rect.h - 10.0 * s }, color(opaqueOver(surface(), chrome.menu_hover)), 6.0 * s);
            const label = fullTabLabel(state, tab);
            const font = FULL_TAB_FONT * s;
            const label_w = text_measure.textWidth(.ui_bold, font, label);
            const label_x = rect.x + 8.0 * s;
            queueBoldText(state, .{ .x = label_x, .y = rect.y + (rect.h - font * 1.35) * 0.5 - 1.0 * s, .w = label_w + 1.0, .h = font * 1.35 }, label, color(if (selected or hovered) chrome.text else chrome.text_muted), font, column);
            const badge = fullTabBadge(state, tab);
            if (badge.len > 0) {
                const badge_h = 17.0 * s;
                const badge_w = tabBadgeWidth(state, tab, s) - 6.0 * s;
                const badge_rect: palette.Rect = .{ .x = label_x + label_w + 6.0 * s, .y = rect.y + (rect.h - badge_h) * 0.5 - 1.0 * s, .w = badge_w, .h = badge_h };
                queueRoundedRect(state, badge_rect, color(chrome.warning), badge_h * 0.5);
                queueCenteredText(state, badge_rect, badge, color(surface()), 10.5 * s, .ui_bold, column);
            }
            if (selected) {
                const bar_h = @max(@round(2.0 * s), 2.0);
                queueRect(state, .{ .x = rect.x + 4.0 * s, .y = @round(strip_bottom - bar_h), .w = rect.w - 8.0 * s, .h = bar_h }, color(chrome.accent));
            }
        }
    }
    const body = geometry.tab_body;
    if (companion.full_tab == .needs_you) if (sharedOwner(state)) |owner| {
        needs_view.renderCompanionTab(state, body, owner);
        return;
    };
    const layout = fullTabLayout(state, geometry);
    const name = companion.identity.name.slice();
    switch (companion.full_tab) {
        .needs_you => {
            for (0..layout.card_count) |index| {
                if (layout.card_rects[index].w > 0.0) renderNeedsCard(state, layout.card_rects[index], index, layout.card_buttons[index][0..layout.card_button_count[index]]);
            }
            if (layout.approval.w > 0.0) renderApprovalCard(state, layout.approval, layout.deny, layout.approve);
            for (layout.rows[0..layout.row_count], layout.row_ref[0..layout.row_count]) |rect, ref| renderInboxRow(state, rect, &companion.inbox[ref]);
            if (layout.card_count == 0 and layout.row_count == 0 and layout.approval.w <= 0.0) {
                if (remoteNeedsYouElsewhere(state)) |remote| {
                    // A remote companion's cards live on its host; this client
                    // has none to list, so say where they wait instead of
                    // contradicting the badge with "All clear".
                    renderTabEmpty(state, body, framePrint(state, "{d} waiting on {s}", .{ remote.count, remote.host }), framePrint(state, "{s} lives on {s}. Answer its requests in Verde on {s} or on your phone.", .{ name, remote.host, remote.host }));
                } else {
                    renderTabEmpty(state, body, "All clear", framePrint(state, "Nothing needs you right now. Approvals, workspace requests and routine proposals from {s} land here.", .{name}));
                }
            }
        },
        .crew => {
            for (layout.rows[0..layout.row_count], layout.row_ref[0..layout.row_count], layout.caption_before[0..layout.row_count]) |rect, ref, caption| {
                if (caption) |label_rect| {
                    const label = framePrint(state, "{s}", .{crewPlaceLabel(state, &companion.crew[ref])});
                    queueBoldText(state, label_rect, truncatedText(state, .ui_bold, 10.5 * s, label_rect.w, label), color(chrome.text_subtle), 10.5 * s, body);
                }
                renderCrewRow(state, rect, &companion.crew[ref]);
            }
            if (companion.crew_count > 0) renderSectionHeading(state, .{ .x = body.x, .y = body.y, .w = body.w, .h = 16.0 * s }, "CREW BY WORKSPACE", body);
            if (companion.crew_count == 0) renderTabEmpty(state, body, "No crew yet", framePrint(state, "Chats {s} opens in your workspaces show up here, grouped by workspace.", .{name}));
            if (layout.next_card.w > 0.0) renderNextUp(state, &layout);
        },
        .routines => {
            for (0..layout.card_count) |index| {
                if (layout.card_rects[index].w > 0.0) renderNeedsCard(state, layout.card_rects[index], index, layout.card_buttons[index][0..layout.card_button_count[index]]);
            }
            renderSchedules(state, geometry);
        },
        .activity => renderActivityTab(state, body),
        .files => files_panel.render(state, body),
        .memory => memory_panel.render(state, body),
        .skills => skills_panel.render(state, body),
        .rules => rules_panel.render(state, body),
        .decisions => delegations_panel.render(state, body),
        .settings => {
            renderTabMessage(state, .{ .x = body.x, .y = body.y, .w = body.w, .h = 60.0 * s }, "Appearance, which workspaces it works in, autonomy, and brain.");
            const hovered = headerButtonHovered(state, layout.button);
            queuePanel(state, layout.button, color(headerButtonFill(hovered)), color(chrome.border), 8.0 * s, 1.0 * s);
            queueCenteredText(state, layout.button, framePrint(state, "Edit {s}…", .{name}), color(chrome.text), 12.0 * s, .ui_bold, layout.button);
            renderBudgetAndFreely(state, layout.budget_dec, layout.budget_inc, layout.freely, body);
        },
    }
}

/// "Daily budget  [−] 20 [+]" and the "May create routines freely" switch.
fn renderBudgetAndFreely(state: *runtime.AppState, dec: palette.Rect, inc: palette.Rect, freely: palette.Rect, clip: palette.Rect) void {
    const s = companionScale();
    const chrome = theme.companionChrome();
    const active = state.companion_roster.activeConst() orelse return;
    _ = dec;
    _ = inc;
    const toggle_w = 30.0 * s;
    const toggle: palette.Rect = .{ .x = freely.x + freely.w - toggle_w, .y = freely.y + (freely.h - 16.0 * s) * 0.5, .w = toggle_w, .h = 16.0 * s };
    if (headerButtonHovered(state, freely)) queueRoundedRect(state, freely, color(opaqueOver(surface(), chrome.menu_hover)), 7.0 * s);
    queueText(state, .{ .x = freely.x, .y = freely.y + (freely.h - 17.0 * s) * 0.5, .w = @max(toggle.x - freely.x - 8.0 * s, 0.0), .h = 17.0 * s }, "May create routines freely", color(chrome.text), 12.0 * s, clip);
    const on = active.routines_freely;
    queuePanel(state, toggle, color(if (on) chrome.accent else hairline()), color(if (on) chrome.accent else hairline()), toggle.h * 0.5, 1.0 * s);
    const knob = toggle.h - 4.0 * s;
    queueRoundedRect(state, .{ .x = if (on) toggle.x + toggle.w - knob - 2.0 * s else toggle.x + 2.0 * s, .y = toggle.y + 2.0 * s, .w = knob, .h = knob }, color(chrome.text), knob * 0.5);
}

// NEXT UP: the companion's next routine, with Stop and Redirect….
fn renderNextUp(state: *runtime.AppState, layout: *const FullTabLayout) void {
    const s = companionScale();
    const chrome = theme.companionChrome();
    const companion = &state.companion_controller;
    const card = layout.next_card;
    const row = &companion.schedules[layout.next_schedule];
    renderSectionHeading(state, .{ .x = card.x, .y = card.y - 20.0 * s, .w = card.w, .h = 16.0 * s }, "NEXT UP", .{ .x = card.x, .y = card.y - 22.0 * s, .w = card.w, .h = card.h + 22.0 * s });
    renderRailCard(state, card, chrome.accent);
    const text_w = card.w - 20.0 * s;
    queueBoldText(state, .{ .x = card.x + 10.0 * s, .y = card.y + 8.0 * s, .w = text_w, .h = 15.0 * s }, truncatedText(state, .ui_bold, 11.5 * s, text_w, framePrint(state, "Planned by {s} · {s}", .{ companion.identity.name.slice(), row.repeat_text.slice() })), color(chrome.text), 11.5 * s, card);
    queueText(state, .{ .x = card.x + 10.0 * s, .y = card.y + 27.0 * s, .w = text_w, .h = 15.0 * s }, truncatedText(state, .ui, 11.5 * s, text_w, row.name.slice()), color(chrome.text_muted), 11.5 * s, card);
    for ([_]palette.Rect{ layout.next_stop, layout.next_redirect }, [_][]const u8{ "Stop", "Redirect…" }) |rect, label| {
        queuePanel(state, rect, color(headerButtonFill(headerButtonHovered(state, rect))), color(chrome.border), 7.0 * s, 1.0 * s);
        queueCenteredText(state, rect, label, color(chrome.text), 11.0 * s, .ui_bold, card);
    }
}

/// The cards as last drawn: a refresh can put another one at the same place.
var drawn_cards: [controller.MAX_CARDS]u64 = @splat(0);

fn cardKey(card: *const controller.NeedsCard) u64 {
    var hash = std.hash.Wyhash.init(@backingInt(card.kind));
    inline for (.{ "id", "turn_id", "call_id", "ref", "summary" }) |field| hash.update(&@field(card, field).storage);
    return hash.final();
}

fn handleCardAction(state: *runtime.AppState, index: usize, choice: u8) void {
    const companion = &state.companion_controller;
    if (index >= companion.card_count or cardKey(&companion.cards[index]) != drawn_cards[index]) {
        return state.setSidebarNotice("This request changed, so nothing was answered. Review the current request.");
    }
    if (index < companion.card_count and companion.cards[index].kind == .blocked and choice == 1) {
        // In-place Dismiss for blocked cards so every Needs-you item is resolvable.
        var i = index;
        while (i + 1 < companion.card_count) : (i += 1) {
            companion.cards[i] = companion.cards[i + 1];
        }
        companion.card_count -= 1;
        state.markDirty();
        return;
    }
    state.resolveCompanionCard(index, choice);
}

/// A right-panel card: crisp opaque elevated surface with a subtle semantic
/// hairline border (no muddy translucent wash or corner-clipping edge slab).
fn renderRailCard(state: *runtime.AppState, rect: palette.Rect, accent: [4]f32) void {
    const s = companionScale();
    const fill = if (theme.isLightPalette()) theme.COLOR_PANEL else theme.ui.surfaceElevated();
    const border = theme.mix(theme.ui.borderSubtle(), accent, if (theme.isLightPalette()) 0.42 else 0.48);
    queuePanel(state, theme.ui.snapEdges(rect), color(fill), color(border), theme.ui.RADIUS_MD * s, theme.ui.hairlineWidth());
}

fn isPrimaryCardButton(nth: usize, label: []const u8) bool {
    return nth == 0 and !std.mem.eql(u8, label, "View details");
}

/// A needs-you card: semantic badge + bold title, wrapped summary/command body,
/// and accessible action buttons.
fn renderNeedsCard(state: *runtime.AppState, rect: palette.Rect, index: usize, buttons: []const palette.Rect) void {
    const card = &state.companion_controller.cards[index];
    drawn_cards[index] = cardKey(card);
    const s = companionScale();
    const chrome = theme.companionChrome();
    const accent = switch (card.kind) {
        .budget, .routine_proposal, .workspace_request, .approval, .self_change, .decision => chrome.warning,
        .blocked => chrome.danger,
        .other => chrome.text_subtle,
    };
    renderRailCard(state, rect, accent);
    const kind = switch (card.kind) {
        .approval => "Approval",
        .routine_proposal => "Routine",
        .workspace_request => "Workspace",
        .budget => "Budget",
        .blocked => "Blocked",
        .self_change => "Change",
        .decision => "Decision",
        .other => "Needs you",
    };
    const pad_x = 14.0 * s;
    const text_x = rect.x + pad_x;
    const text_w = @max(rect.w - pad_x * 2.0, 24.0 * s);
    const header_y = rect.y + 12.0 * s;

    // Compact semantic badge pill + bold card title on row 1.
    const badge_font = 11.0 * s;
    const badge_h = 20.0 * s;
    const badge_w = @min(text_measure.textWidth(.ui_bold, badge_font, kind) + 14.0 * s, text_w * 0.45);
    const badge_rect = theme.ui.snapEdges(palette.Rect{ .x = text_x, .y = header_y, .w = badge_w, .h = badge_h });
    const card_bg = if (theme.isLightPalette()) theme.COLOR_PANEL else theme.ui.surfaceElevated();
    const badge_fill = opaqueOver(card_bg, theme.wash(accent, 42));
    const badge_border = theme.mix(theme.ui.borderSubtle(), accent, 0.50);
    const badge_fg = theme.legibleOn(accent, badge_fill);
    queuePanel(state, badge_rect, color(badge_fill), color(badge_border), badge_h * 0.5, theme.ui.hairlineWidth());
    queueCenteredText(state, badge_rect, kind, color(badge_fg), badge_font, .ui_bold, badge_rect);

    const title_x = badge_rect.x + badge_rect.w + 8.0 * s;
    const title_w = @max(text_x + text_w - title_x, 0.0);
    if (title_w > 12.0 * s) {
        queueBoldText(
            state,
            .{ .x = title_x, .y = header_y + 1.0 * s, .w = title_w, .h = 18.0 * s },
            truncatedText(state, .ui_bold, 13.0 * s, title_w, card.title.slice()),
            color(chrome.text),
            13.0 * s,
            rect,
        );
    }

    // Wrapped summary or recessed monospace command block on rows 2..4.
    const m = needsCardBodyMetrics(card, rect.w, s);
    const body_top = header_y + badge_h + 8.0 * s;
    const is_cmd = card.kind == .approval;
    const body_x = if (is_cmd) text_x + 8.0 * s else text_x;
    const body_w = if (is_cmd) @max(text_w - 16.0 * s, 20.0 * s) else text_w;
    if (is_cmd) {
        const cmd_box = theme.ui.snapEdges(palette.Rect{ .x = text_x, .y = body_top, .w = text_w, .h = m.body_h });
        queuePanel(state, cmd_box, color(theme.ui.surfaceInput()), color(theme.ui.borderSubtle()), theme.ui.RADIUS_SM * s, theme.ui.hairlineWidth());
    }
    var ly = body_top + m.box_pad_y;
    for (0..m.lines.count) |line_idx| {
        const line = m.lines.lines[line_idx];
        const draw_line = if (line_idx == m.lines.count - 1)
            truncatedText(state, m.role, m.font_size, body_w, line)
        else
            line;
        state.palette_overlay_batch.roleText(
            state.allocator,
            nonNegativeRect(.{ .x = body_x, .y = ly, .w = body_w, .h = m.line_h }),
            draw_line,
            color(if (is_cmd) chrome.text else chrome.text_muted),
            m.font_size,
            m.role,
            null,
            nonNegativeRect(rect),
        ) catch {};
        ly += m.line_h;
    }

    var labels: [MAX_CARD_BUTTONS][]const u8 = undefined;
    const names = cardButtons(state, card, &labels);
    for (buttons, names, 0..) |button, label, nth| {
        const primary = isPrimaryCardButton(nth, label);
        const danger = std.mem.eql(u8, label, "Deny");
        const hovered = headerButtonHovered(state, button);
        const btn_fill = if (primary) theme.ui.primaryButtonFill(hovered) else if (hovered) theme.ui.surfaceControlHover() else theme.ui.surfaceControl();
        const btn_border = if (primary) theme.ui.primaryButtonBorder(hovered) else if (hovered) theme.ui.borderControlHover() else theme.ui.borderControl();
        const btn_fg = if (primary) theme.ui.primaryButtonText() else if (danger) chrome.danger else chrome.text;
        queuePanel(state, theme.ui.snapEdges(button), color(btn_fill), color(btn_border), theme.ui.RADIUS_SM * s, theme.ui.hairlineWidth());
        queueCenteredText(state, button, truncatedText(state, .ui_bold, 12.0 * s, button.w - 10.0 * s, label), color(btn_fg), 12.0 * s, .ui_bold, button);
    }
}

// Activity: newest first, "5m ago · kind" over the summary.
fn renderActivityTab(state: *runtime.AppState, body: palette.Rect) void {
    const s = companionScale();
    const chrome = theme.companionChrome();
    const companion = &state.companion_controller;
    if (companion.activity_event_count == 0) {
        if (companion.activity_loaded) renderTabEmpty(state, body, "Nothing yet", "Chats it opens, crew results, routine runs and approvals show up here.") else renderTabMessage(state, body, "Loading activity…");
        return;
    }
    const now_ms = platform_runtime.unixTimestampMs();
    var y = body.y;
    for (companion.activity_events[0..companion.activity_event_count]) |*event| {
        if (y + 40.0 * s > body.y + body.h) break;
        var buffer: [64]u8 = undefined;
        const when = formatAgo(&buffer, event.ts_ms, now_ms);
        queueText(state, .{ .x = body.x, .y = y, .w = body.w, .h = 15.0 * s }, framePrint(state, "{s} · {s}", .{ when, event.kind.slice() }), color(chrome.text_subtle), 10.5 * s, body);
        queueText(state, .{ .x = body.x, .y = y + 16.0 * s, .w = body.w, .h = 17.0 * s }, truncatedText(state, .ui, 12.0 * s, body.w, event.summary.slice()), color(chrome.text), 12.0 * s, body);
        y += 40.0 * s;
    }
}

fn formatAgo(buffer: []u8, ts_ms: i64, now_ms: i64) []const u8 {
    const minutes = @divFloor(@max(now_ms - ts_ms, 0), std.time.ms_per_min);
    if (minutes < 1) return "just now";
    if (minutes < 60) return std.fmt.bufPrint(buffer, "{d}m ago", .{minutes}) catch "";
    if (minutes < 24 * 60) return std.fmt.bufPrint(buffer, "{d}h ago", .{@divFloor(minutes, 60)}) catch "";
    return std.fmt.bufPrint(buffer, "{d}d ago", .{@divFloor(minutes, 24 * 60)}) catch "";
}

/// Small caps section heading ("CREW BY WORKSPACE", "NEXT UP").
fn renderSectionHeading(state: *runtime.AppState, rect: palette.Rect, text: []const u8, clip: palette.Rect) void {
    const s = companionScale();
    queueBoldText(state, rect, text, color(theme.companionChrome().text_subtle), 11.0 * s, clip);
}

/// A friendly empty state: a title and a muted explanation, centered in
/// the upper part of the tab.
pub fn renderTabEmpty(state: *runtime.AppState, body: palette.Rect, title: []const u8, text: []const u8) void {
    const s = companionScale();
    const chrome = theme.companionChrome();
    const top = body.y + @min(48.0 * s, body.h * 0.15);
    const avatar = 44.0 * s;
    drawChipAvatar(state, state.companion_controller.identity.appearance, .{ .x = body.x + (body.w - avatar) * 0.5, .y = top, .w = avatar, .h = avatar }, body);
    const title_y = top + avatar + 12.0 * s;
    queueCenteredText(state, .{ .x = body.x, .y = title_y, .w = body.w, .h = 20.0 * s }, title, color(chrome.text), 14.0 * s, .ui_bold, body);
    const width = @min(body.w, 280.0 * s);
    const lines = wrapText(text, width, .ui, 13.0 * s, 6);
    for (lines.lines[0..lines.count], 0..) |line, index| {
        queueCenteredText(state, .{ .x = body.x + (body.w - width) * 0.5, .y = title_y + 26.0 * s + @as(f32, @floatFromInt(index)) * 19.0 * s, .w = width, .h = 19.0 * s }, line, color(chrome.text_muted), 13.0 * s, .ui, body);
    }
}

fn renderTabMessage(state: *runtime.AppState, body: palette.Rect, text: []const u8) void {
    const s = companionScale();
    const chrome = theme.companionChrome();
    const lines = wrapText(text, body.w, .ui, 13.0 * s, 8);
    for (lines.lines[0..lines.count], 0..) |line, index| {
        queueText(state, .{ .x = body.x, .y = body.y + @as(f32, @floatFromInt(index)) * 19.0 * s, .w = body.w, .h = 19.0 * s }, line, color(chrome.text_muted), 13.0 * s, body);
    }
}

// Scope popover: All workspaces / Only selected, the checklist, and
// "Include new workspaces automatically" (= All).
const ScopeMenuLayout = struct {
    menu: palette.Rect,
    all: palette.Rect,
    selected: palette.Rect,
    rows: [controller.MAX_SHEET_WORKSPACES]palette.Rect,
    row_count: usize,
    include_new: palette.Rect,
};

fn scopeMenuLayout(state: *runtime.AppState, geometry: Geometry) ScopeMenuLayout {
    const s = companionScale();
    const sheet = &state.companion_controller.sheet;
    const anchor = scopeAnchor(geometry);
    const w = 280.0 * s;
    const x = std.math.clamp(anchor.x, geometry.panel.x + 8.0 * s, @max(geometry.panel.x + geometry.panel.w - w - 8.0 * s, geometry.panel.x));
    var layout: ScopeMenuLayout = undefined;
    var y = anchor.y + anchor.h + 10.0 * s;
    const top = y - 4.0 * s;
    // "WHERE CAN <NAME> WORK?"
    y += 24.0 * s;
    layout.all = .{ .x = x + 6.0 * s, .y = y, .w = w - 12.0 * s, .h = 30.0 * s };
    y += 30.0 * s;
    layout.selected = .{ .x = x + 6.0 * s, .y = y, .w = w - 12.0 * s, .h = 30.0 * s };
    y += 34.0 * s;
    const max_bottom = geometry.panel.y + geometry.panel.h - 60.0 * s;
    layout.row_count = 0;
    for (0..sheet.workspace_count) |index| {
        if (y + 28.0 * s > max_bottom) break;
        layout.rows[index] = .{ .x = x + 14.0 * s, .y = y, .w = w - 28.0 * s, .h = 28.0 * s };
        layout.row_count += 1;
        y += 28.0 * s;
    }
    y += 6.0 * s;
    layout.include_new = .{ .x = x + 6.0 * s, .y = y, .w = w - 12.0 * s, .h = 30.0 * s };
    y += 30.0 * s;
    // Footnote: outside its scope it has to ask first.
    y += 36.0 * s;
    layout.menu = .{ .x = x, .y = top, .w = w, .h = y + 6.0 * s - top };
    return layout;
}

fn registerScopeMenuHits(state: *runtime.AppState, geometry: Geometry) void {
    const companion = &state.companion_controller;
    const layout = scopeMenuLayout(state, geometry);
    companion.sheet.stop_count = 0;
    companion.addHit(geometry.window, .menu_dismiss);
    companion.addHit(layout.menu, .body);
    addMenuHit(companion, layout.all, .sheet_scope, 0);
    addMenuHit(companion, layout.selected, .sheet_scope, 1);
    for (layout.rows[0..layout.row_count], 0..) |rect, index| addMenuHit(companion, rect, .sheet_scope_workspace, index);
    // "Include new workspaces automatically" is the All scope.
    addMenuHit(companion, layout.include_new, .sheet_scope, 2);
}

fn renderScopeMenu(state: *runtime.AppState, geometry: Geometry) void {
    const s = companionScale();
    const chrome = theme.companionChrome();
    const layout = scopeMenuLayout(state, geometry);
    renderMenuSurface(state, layout.menu);
    const active = state.companion_roster.activeConst() orelse return;
    const all = active.scope == .all;
    const name = active.name.slice();
    var upper_buf: [companion_roster.NAME_CAPACITY]u8 = undefined;
    const upper = std.ascii.upperString(upper_buf[0..name.len], name);
    queueBoldText(state, .{ .x = layout.menu.x + 14.0 * s, .y = layout.menu.y + 10.0 * s, .w = layout.menu.w - 28.0 * s, .h = 15.0 * s }, framePrint(state, "WHERE CAN {s} WORK?", .{upper}), color(chrome.text_subtle), 10.5 * s, layout.menu);
    {
        const count = framePrint(state, "{d}", .{state.companion_controller.sheet.workspace_count});
        const count_w = text_measure.textWidth(.ui, 11.5 * s, count);
        queueText(state, .{ .x = layout.all.x + layout.all.w - count_w - 10.0 * s, .y = layout.all.y + (layout.all.h - 16.0 * s) * 0.5, .w = count_w + 1.0, .h = 16.0 * s }, count, color(chrome.text_subtle), 11.5 * s, layout.all);
    }
    {
        const note_y = layout.include_new.y + layout.include_new.h + 4.0 * s;
        const note_w = layout.menu.w - 28.0 * s;
        const lines = wrapText(framePrint(state, "Outside its scope, {s} has to ask first, and the request shows up in Needs you.", .{name}), note_w, .ui, 11.0 * s, 2);
        for (lines.lines[0..lines.count], 0..) |line, index| {
            queueText(state, .{ .x = layout.menu.x + 14.0 * s, .y = note_y + @as(f32, @floatFromInt(index)) * 15.0 * s, .w = note_w, .h = 15.0 * s }, line, color(chrome.text_subtle), 11.0 * s, layout.menu);
        }
    }
    const options = [_]struct { rect: palette.Rect, label: []const u8, on: bool, index: usize }{
        .{ .rect = layout.all, .label = "All workspaces", .on = all, .index = 0 },
        .{ .rect = layout.selected, .label = "Only selected…", .on = !all, .index = 1 },
    };
    for (options) |option| {
        renderMenuRowHighlight(state, option.rect, .sheet_scope, option.index);
        const dot = 13.0 * s;
        const dot_rect: palette.Rect = .{ .x = option.rect.x + 8.0 * s, .y = option.rect.y + (option.rect.h - dot) * 0.5, .w = dot, .h = dot };
        queuePanel(state, dot_rect, color(chrome.surface_deep), color(if (option.on) chrome.accent else chrome.text_subtle), dot * 0.5, 1.5 * s);
        if (option.on) queueRoundedRect(state, .{ .x = dot_rect.x + 3.5 * s, .y = dot_rect.y + 3.5 * s, .w = dot - 7.0 * s, .h = dot - 7.0 * s }, color(chrome.accent), (dot - 7.0 * s) * 0.5);
        queueText(state, .{ .x = dot_rect.x + dot + 8.0 * s, .y = option.rect.y + (option.rect.h - 17.0 * s) * 0.5, .w = option.rect.w - dot - 24.0 * s, .h = 17.0 * s }, option.label, color(chrome.text), 12.5 * s, option.rect);
    }
    const sheet = &state.companion_controller.sheet;
    for (layout.rows[0..layout.row_count], 0..) |rect, index| {
        renderMenuRowHighlight(state, rect, .sheet_scope_workspace, index);
        const checked = all or active.scopeIncludes(sheet.workspaces[index].id.slice());
        const box = 14.0 * s;
        const box_rect: palette.Rect = .{ .x = rect.x + 6.0 * s, .y = rect.y + (rect.h - box) * 0.5, .w = box, .h = box };
        queuePanel(state, box_rect, color(if (checked) chrome.accent else chrome.surface_deep), color(if (checked) chrome.accent else chrome.text_subtle), 4.0 * s, 1.5 * s);
        if (checked) queueCenteredText(state, box_rect, "✓", color(chrome.accent_fg), 10.0 * s, .ui_bold, rect);
        const text_w = rect.w - box - 20.0 * s;
        queueText(state, .{ .x = box_rect.x + box + 8.0 * s, .y = rect.y + (rect.h - 17.0 * s) * 0.5, .w = text_w, .h = 17.0 * s }, truncatedText(state, .ui, 12.5 * s, text_w, sheet.workspaces[index].label.slice()), color(if (all) chrome.text_muted else chrome.text), 12.5 * s, rect);
    }
    renderMenuRowHighlight(state, layout.include_new, .sheet_scope, 2);
    const toggle_w = 30.0 * s;
    const toggle: palette.Rect = .{ .x = layout.include_new.x + layout.include_new.w - toggle_w - 8.0 * s, .y = layout.include_new.y + (layout.include_new.h - 16.0 * s) * 0.5, .w = toggle_w, .h = 16.0 * s };
    queueText(state, .{ .x = layout.include_new.x + 8.0 * s, .y = layout.include_new.y + (layout.include_new.h - 17.0 * s) * 0.5, .w = toggle.x - layout.include_new.x - 12.0 * s, .h = 17.0 * s }, "Include new workspaces automatically", color(chrome.text), 12.0 * s, layout.include_new);
    queuePanel(state, toggle, color(if (all) chrome.accent else hairline()), color(if (all) chrome.accent else hairline()), toggle.h * 0.5, 1.0 * s);
    const knob = toggle.h - 4.0 * s;
    queueRoundedRect(state, .{ .x = if (all) toggle.x + toggle.w - knob - 2.0 * s else toggle.x + 2.0 * s, .y = toggle.y + 2.0 * s, .w = knob, .h = knob }, color(chrome.text), knob * 0.5);
}

// "⋯": all companion actions in one place (deduplicated from Juniper ▾).
const MORE_ACTIONS = [_]controller.HitAction{ .full_scope, .brain_menu, .menu_edit, .menu_rename, .menu_orders, .menu_new_conversation, .menu_lead, .menu_remove };
const MoreMenuLayout = struct { menu: palette.Rect, rows: [MORE_ACTIONS.len]palette.Rect };

fn moreMenuLayout(geometry: Geometry) MoreMenuLayout {
    const s = companionScale();
    const w = 280.0 * s;
    const x = @max(geometry.more_button.x + geometry.more_button.w - w, geometry.header.x + 8.0 * s);
    var layout: MoreMenuLayout = undefined;
    var y = geometry.more_button.y + geometry.more_button.h + 8.0 * s;
    const top = y - 4.0 * s;
    for (&layout.rows) |*row| {
        row.* = .{ .x = x + 6.0 * s, .y = y, .w = w - 12.0 * s, .h = MENU_ACTION_HEIGHT * s };
        y += MENU_ACTION_HEIGHT * s;
    }
    layout.menu = .{ .x = x, .y = top, .w = w, .h = y + 6.0 * s - top };
    return layout;
}

fn registerMoreMenuHits(state: *runtime.AppState, geometry: Geometry) void {
    const companion = &state.companion_controller;
    const layout = moreMenuLayout(geometry);
    companion.sheet.stop_count = 0;
    companion.addHit(geometry.window, .menu_dismiss);
    companion.addHit(layout.menu, .body);
    for (layout.rows, MORE_ACTIONS) |rect, action| addMenuHit(companion, rect, action, 0);
}

fn renderMoreMenu(state: *runtime.AppState, geometry: Geometry) void {
    const companion = &state.companion_controller;
    const layout = moreMenuLayout(geometry);
    renderMenuSurface(state, layout.menu);
    const name = companion.identity.name.slice();
    const lead = if (state.companion_roster.activeConst()) |active| active.lead else false;
    for (layout.rows, MORE_ACTIONS) |rect, action| {
        renderMenuRowHighlight(state, rect, action, 0);
        const label = switch (action) {
            .full_scope => framePrint(state, "Works across: {s}\u{2026}", .{scopeLabel(state)["↔ ".len..]}),
            .brain_menu => framePrint(state, "Brain: {s}\u{2026}", .{brainLabel(state)}),
            .menu_edit => framePrint(state, "Edit {s}\u{2026}", .{name}),
            .menu_rename => framePrint(state, "Rename {s}\u{2026}", .{name}),
            .menu_orders => "Standing orders\u{2026}",
            .menu_new_conversation => "New conversation",
            .menu_lead => if (lead) "★ Lead companion" else "Make lead ★",
            else => if (companion.remove_armed) framePrint(state, "Delete {s}? Click again", .{name}) else framePrint(state, "Delete {s}", .{name}),
        };
        renderMenuAction(state, rect, label, action == .menu_remove);
    }
}

// ---- right-panel text input -----------------------------------------------------

// Closing the inspector or changing its page hands input back immediately,
// without discarding an unsaved memory draft or an open rule editor.
fn inspectorFieldsVisible(state: *const runtime.AppState) bool {
    if (!state.isCompanionEnabled()) return false;
    if (state.companion_controller.menu.isSheet()) return false;
    if (state.companionMainViewActive()) return state.isSidePanelOpen() and state.companion_controller.inspector_page == .companion and inspector_body.w > 0 and inspector_body.h > 0;
    return state.companion_controller.visibility == .sidecar_open;
}

/// `tab` is on screen in the sidecar or the main view's inspector.
fn inspectorTabShown(state: *const runtime.AppState, tab: controller.FullTab) bool {
    return state.companion_controller.full_tab == tab and inspectorFieldsVisible(state);
}

fn inspectorTabBody(state: *runtime.AppState) palette.Rect {
    const companion = &state.companion_controller;
    return (mainViewGeometry(state) orelse computeGeometry(state, companion.frame_width, companion.frame_height)).tab_body;
}

pub fn filesTabBody(state: *runtime.AppState) palette.Rect {
    return inspectorTabBody(state);
}

fn releaseHiddenInspectorInput(state: *runtime.AppState) bool {
    const visible = inspectorFieldsVisible(state);
    if (!inspectorTabShown(state, .memory)) memory_panel.blur();
    if (!inspectorTabShown(state, .skills)) skills_panel.blur();
    if (!inspectorTabShown(state, .rules)) rules_panel.blurField();
    if (!inspectorTabShown(state, .decisions)) delegations_panel.blurField();
    return visible;
}

/// Keeps platform text input on while the create sheet's name field is focused.
pub fn sheetWantsTextInput(state: *const runtime.AppState) bool {
    if (!state.isCompanionEnabled()) return false;
    const companion = &state.companion_controller;
    return companion.visibility == .sidecar_open and companion.menu == .create and companion.sheet.focusIs(.sheet_name_field, 0);
}

/// Keeps platform text input on while a right-panel text field is focused.
pub fn inspectorWantsTextInput(state: *const runtime.AppState) bool {
    return inspectorFieldsVisible(state) and (rules_panel.wantsTextInput(state) or delegations_panel.wantsTextInput(state) or memory_panel.wantsTextInput(state) or skills_panel.wantsTextInput(state));
}

/// Keys for the focused text field of the Rules, Memory or Skills tab.
pub fn handleInspectorKeyDown(state: *runtime.AppState, event: *const palette.event.KeyEvent) bool {
    if (!releaseHiddenInspectorInput(state)) return false;
    if (rules_panel.handleKeyDown(state, event) or delegations_panel.handleKeyDown(state, event)) return true;
    if (inspectorTabShown(state, .skills)) {
        if (!skills_panel.handleKey(state, inspectorTabBody(state), event)) return false;
        refreshAfterKey(state);
        return true;
    }
    return inspectorTabShown(state, .memory) and memory_panel.handleKey(state, inspectorTabBody(state), event);
}

pub fn handleInspectorTextInput(state: *runtime.AppState, text: []const u8) bool {
    if (!releaseHiddenInspectorInput(state)) return false;
    if (rules_panel.handleTextInput(state, text) or delegations_panel.handleTextInput(state, text)) return true;
    if (inspectorTabShown(state, .skills)) return skills_panel.handleTextInput(state, text);
    return inspectorTabShown(state, .memory) and memory_panel.handleTextInput(state, text);
}

// ---- create / edit sheets ---------------------------------------------------
//
// Both sheets cover the whole panel: a fixed header, a scrolling body, and a
// fixed footer. One walker (`sheetBody`, `sheetHeader`, `sheetFooter`) lays
// every control out once and either registers its hit and keyboard stop or
// draws it, so click targets, Tab order, and pixels cannot drift apart.

const SHEET_PAD: f32 = 16.0;
const SHEET_HEADER_H: f32 = 56.0;
const SHEET_FOOTER_H: f32 = 60.0;
const SHEET_LABEL_H: f32 = 24.0;
const SHEET_GAP: f32 = 14.0;
const SHEET_FIELD_H: f32 = 34.0;
const SHEET_CHIP_H: f32 = 28.0;
const SHEET_BUTTON_H: f32 = 32.0;
const SHEET_ROW_H: f32 = 32.0;
const SHEET_FONT: f32 = 12.5;
const SHEET_SMALL_FONT: f32 = 11.0;
const SHEET_PREVIEW_H: f32 = 88.0;
const LOOK_COLUMNS: usize = 5;
const SHAPE_COLUMNS: usize = 5;
const COLOR_COLUMNS: usize = 7;
/// Auto, Original, then the swatches.
const COLOR_CHOICES: usize = 2 + companion_roster.Color.SWATCHES.len;
const SWATCH_SIZE: f32 = 28.0;
/// Model chips the create sheet lists for one harness.
const MAX_SHEET_MODELS: usize = 32;
/// Dice suggestions; the user can type anything.
const NAME_SUGGESTIONS = [_][]const u8{
    // Original Verde companion names
    "Juniper", "Otto",    "Kai",      "Pip",       "Nova",       "Basil",     "Fern",     "Milo",
    "Sage",    "Hazel",   "Indigo",   "Rook",
    // Botanical & woodland
         "Alder",      "Aloe",      "Anise",    "Ash",
    "Aspen",   "Aster",   "Birch",    "Bramble",   "Briar",      "Briony",    "Calla",    "Camellia",
    "Cedar",   "Clover",  "Cypress",  "Dahlia",    "Daisy",      "Elder",     "Elm",      "Fennel",
    "Fig",     "Flora",   "Freesia",  "Ginger",    "Gorse",      "Hawthorne", "Heath",    "Heather",
    "Holly",   "Iris",    "Ivy",      "Jasmine",   "Larch",      "Laurel",    "Lavender", "Lilac",
    "Linden",  "Lotus",   "Lupine",   "Magnolia",  "Maple",      "Marigold",  "Meadow",   "Mint",
    "Moss",    "Myrtle",  "Nettle",   "Olive",     "Orchid",     "Peony",     "Petal",    "Pine",
    "Poppy",   "Reed",    "Rosemary", "Rowan",     "Sorrel",     "Spruce",    "Tansy",    "Thistle",
    "Thyme",   "Willow",  "Yarrow",   "Yew",
    // Birds, fauna & woodland creatures
          "Badger",     "Bear",      "Crane",    "Dove",
    "Egret",   "Falcon",  "Fawn",     "Finch",     "Fox",        "Goldfinch", "Gosling",  "Gull",
    "Hawk",    "Heron",   "Jay",      "Kestrel",   "Kingfisher", "Kit",       "Kiwi",     "Lark",
    "Linnet",  "Lynx",    "Magpie",   "Martin",    "Merlin",     "Mink",      "Newt",     "Oriole",
    "Osprey",  "Otter",   "Owl",      "Peregrine", "Plover",     "Puffin",    "Quail",    "Raven",
    "Robin",   "Sparrow", "Starling", "Stork",     "Swallow",    "Swift",     "Teal",     "Thrush",
    "Vole",    "Wagtail", "Warbler",  "Wren",
    // Earth, mineral, sky & weather
         "Agate",      "Amber",     "Beryl",    "Cairn",
    "Canyon",  "Chalk",   "Cinder",   "Cloud",     "Cobalt",     "Comet",     "Coral",    "Cove",
    "Creek",   "Crest",   "Dawn",     "Delta",     "Dew",        "Drift",     "Dune",     "Dusk",
    "Echo",    "Ember",   "Estuary",  "Flint",     "Frost",      "Gale",      "Garnet",   "Glade",
    "Glen",    "Granite", "Harbor",   "Haven",     "Horizon",    "Jade",      "Jasper",   "Lagoon",
    "Lapis",   "Mica",    "Mist",     "Nimbus",    "Onyx",       "Opal",      "Pearl",    "Pebble",
    "Quartz",  "Rain",    "Reef",     "Ridge",     "River",      "Shore",     "Slate",    "Solstice",
    "Summit",  "Zephyr",
    // Craft, warmth & studio
     "Acorn",    "Anvil",     "Atlas",      "Beacon",    "Bell",     "Bobbin",
    "Bough",   "Brass",   "Brook",    "Buckle",    "Candle",     "Canopy",    "Chime",    "Cinnabar",
    "Clove",   "Compass", "Copper",   "Cork",      "Hearth",     "Ink",       "Ivory",    "Kettle",
    "Kiln",    "Lantern", "Latch",    "Linen",     "Loom",       "Lute",      "Marble",   "Mortar",
    "Nutmeg",  "Oaken",   "Ochre",    "Parchment", "Plumb",      "Prism",     "Quill",    "Ribbon",
    "Saffron", "Seam",    "Shuttle",  "Spool",     "Thimble",    "Timber",    "Tinker",   "Velvet",
    "Wicker",
    // Classic & friendly given names
     "Ada",     "Albie",    "Alma",      "Alva",       "Amos",      "Ansel",    "Arlo",
    "Arthur",  "Astrid",  "August",   "Bea",       "Beatrix",    "Beckett",   "Beni",     "Bram",
    "Bruno",   "Cal",     "Callum",   "Camille",   "Caro",       "Casper",    "Celia",    "Clara",
    "Cleo",    "Clyde",   "Cora",     "Cosmo",     "Cyrus",      "Dalia",     "Dashiell", "Delia",
    "Desmond", "Eden",    "Edith",    "Eira",      "Eli",        "Elio",      "Ella",     "Ellis",
    "Eloise",  "Emil",    "Enid",     "Esme",      "Etta",       "Ezra",      "Felix",    "Finn",
    "Frances", "Freya",   "Fritz",    "Galen",     "Gemma",      "Gideon",    "Greta",    "Gus",
    "Hal",     "Hanna",   "Henrik",   "Hugo",      "Ida",        "Iggy",      "Imogen",   "Ines",
    "Ira",     "Isaac",   "Isla",     "Ivo",       "Jo",         "Jonas",     "Jude",     "Jules",
    "Juno",    "Kian",    "Kira",     "Klaus",     "Leo",        "Leon",      "Linnea",   "Liv",
    "Lola",    "Lou",     "Luca",     "Lucia",     "Lucy",       "Mae",       "Maeve",    "Magnus",
    "Maren",   "Margot",  "Marlowe",  "Marta",     "Mateo",      "Maude",     "Max",      "Mina",
    "Mira",    "Moira",   "Nadia",    "Nell",      "Nico",       "Nils",      "Nina",     "Noah",
    "Noemi",   "Nora",    "Nori",     "Odin",      "Olga",       "Oliver",    "Ollie",    "Omar",
    "Orla",    "Orson",   "Oscar",    "Oskar",     "Otis",       "Paloma",    "Percy",    "Petra",
    "Phineas", "Pia",     "Polly",    "Quinn",     "Rafael",     "Ramona",    "Ray",      "Remi",
    "Remy",    "Rhea",    "Rio",      "Rory",      "Rosa",       "Roscoe",    "Ruby",     "Rudy",
    "Rune",    "Ruth",    "Sabine",   "Sam",       "Sami",       "Soren",     "Stella",   "Sylvie",
    "Talia",   "Tamsin",  "Thea",     "Theo",      "Tilda",      "Toby",      "Tomas",    "Uma",
    "Vera",    "Vesper",  "Victor",   "Vida",      "Viggo",      "Viola",     "Walt",     "Wanda",
    "Willa",   "Winona",  "Zadie",    "Zara",      "Zeke",       "Zora",
};
const ORIGINAL_SWATCH_FILL = [4]f32{ 0.314, 0.784, 0.471, 1.0 };

var suggestion_seed_nonce: u64 = 0;

fn nextSuggestionSeed() u64 {
    suggestion_seed_nonce +%= 1;
    var entropy: u64 = 0;
    var threaded: std.Io.Threaded = .init_single_threaded;
    var bytes: [8]u8 = undefined;
    if (std.Io.randomSecure(threaded.io(), &bytes)) |_| {
        entropy = std.mem.readInt(u64, &bytes, .little);
    } else |_| {}
    const now_ms: u64 = @bitCast(platform_runtime.unixTimestampMs());
    var x = entropy ^ (now_ms *% 0x9e3779b97f4a7c15) ^ (suggestion_seed_nonce *% 0xbf58476d1ce4e5b9);
    x = (x ^ (x >> 30)) *% 0xbf58476d1ce4e5b9;
    x = (x ^ (x >> 27)) *% 0x94d049bb133111eb;
    return x ^ (x >> 31);
}

/// Shuffled permutation of `NAME_SUGGESTIONS` that yields each unused name at
/// most once per cycle before reshuffling.
const NameSuggestionDeck = struct {
    order: [NAME_SUGGESTIONS.len]u16 = undefined,
    cursor: usize = 0,
    initialized: bool = false,
    last_index: ?u16 = null,

    fn resetWithSeed(self: *NameSuggestionDeck, seed: u64) void {
        for (&self.order, 0..) |*slot, idx| slot.* = @intCast(idx);
        var prng = std.Random.DefaultPrng.init(seed);
        prng.random().shuffle(u16, &self.order);
        if (self.last_index) |last| {
            if (self.order.len > 1 and self.order[0] == last) {
                const swap_idx = 1 + prng.random().uintLessThan(usize, self.order.len - 1);
                std.mem.swap(u16, &self.order[0], &self.order[swap_idx]);
            }
        }
        self.cursor = 0;
        self.initialized = true;
    }

    fn reset(self: *NameSuggestionDeck) void {
        self.last_index = null;
        self.resetWithSeed(nextSuggestionSeed());
    }

    fn nextForRoster(self: *NameSuggestionDeck, roster: *const companion_roster) []const u8 {
        if (!self.initialized) self.reset();
        if (self.pickNext(roster, true)) |name| return name;
        self.resetWithSeed(nextSuggestionSeed());
        if (self.pickNext(roster, true)) |name| return name;
        if (self.cursor >= self.order.len) self.resetWithSeed(nextSuggestionSeed());
        return self.pickNext(roster, false) orelse NAME_SUGGESTIONS[0];
    }

    fn pickNext(self: *NameSuggestionDeck, roster: *const companion_roster, avoid_taken: bool) ?[]const u8 {
        while (self.cursor < self.order.len) {
            const idx = self.order[self.cursor];
            self.cursor += 1;
            const candidate = NAME_SUGGESTIONS[idx];
            if (avoid_taken and roster.nameTaken(candidate, null)) continue;
            self.last_index = idx;
            return candidate;
        }
        return null;
    }
};

var name_suggestions: NameSuggestionDeck = .{};

/// The create sheet's name field (single line, 32 bytes).
var name_field: text_edit.Field = .{ .max_bytes = companion_roster.NAME_CAPACITY };
var name_dragging: bool = false;
/// Where the name text starts, from the last pass, for caret hit-testing.
var name_text_rect: palette.Rect = .{};
/// Horizontal scroll offset for long names inside `name_text_rect`.
var name_scroll_x: f32 = 0.0;
/// Hit under the pointer at the last motion, to repaint hover only on change.
var sheet_hover: ?controller.Hit = null;

const SheetFrame = struct {
    header: palette.Rect,
    /// Scrolling body region.
    viewport: palette.Rect,
    footer: palette.Rect,
    /// Content column.
    x: f32,
    w: f32,
};

fn sheetFrame(geometry: Geometry) SheetFrame {
    const s = companionScale();
    const panel = geometry.panel;
    const pad = SHEET_PAD * s;
    const header: palette.Rect = .{ .x = panel.x, .y = panel.y, .w = panel.w, .h = @min(SHEET_HEADER_H * s, panel.h) };
    const footer_h = @min(SHEET_FOOTER_H * s, @max(panel.h - header.h, 0.0));
    const footer: palette.Rect = .{ .x = panel.x, .y = panel.y + panel.h - footer_h, .w = panel.w, .h = footer_h };
    const viewport: palette.Rect = .{ .x = panel.x, .y = header.y + header.h, .w = panel.w, .h = @max(footer.y - header.y - header.h, 0.0) };
    return .{ .header = header, .viewport = viewport, .footer = footer, .x = panel.x + pad, .w = @max(panel.w - pad * 2.0, 0.0) };
}

const SheetMode = enum { hits, draw };

const SheetPass = struct {
    state: *runtime.AppState,
    mode: SheetMode,
    frame: SheetFrame,
    s: f32,
    /// Content y of the next row (0 = top of the body, before scrolling).
    y: f32 = 0.0,

    fn sheet(self: *const SheetPass) *controller.Sheet {
        return &self.state.companion_controller.sheet;
    }

    /// Screen rect of a body element at content y.
    fn body(self: *const SheetPass, x: f32, content_y: f32, w: f32, h: f32) palette.Rect {
        return .{ .x = x, .y = self.frame.viewport.y + content_y - self.sheet().scroll_y, .w = w, .h = h };
    }

    /// Registers a control's hit (clipped to the body unless `fixed`) and,
    /// with a `stop` identity, its keyboard stop (unclipped).
    fn control(self: *SheetPass, rect: palette.Rect, action: controller.HitAction, index: usize, stop: ?usize, fixed: bool) void {
        if (self.mode != .hits) return;
        const companion = &self.state.companion_controller;
        if (fixed) {
            companion.addIndexedHit(rect, action, index);
        } else if (intersectRects(rect, self.frame.viewport)) |visible| {
            companion.addIndexedHit(visible, action, index);
        }
        if (stop) |identity| companion.sheet.addStop(.{ .action = action, .index = identity, .rect = rect, .scrolls = !fixed });
    }

    fn focused(self: *const SheetPass, action: controller.HitAction, identity: usize) bool {
        const sheet_state = self.sheet();
        return sheet_state.focus_visible and sheet_state.focusIs(action, identity);
    }

    fn hovered(self: *const SheetPass, rect: palette.Rect) bool {
        const x = self.state.transcript_controller.palette_mouse_x;
        const y = self.state.transcript_controller.palette_mouse_y;
        return pointInRect(rect, x, y) and pointInRect(self.frame.viewport, x, y);
    }

    /// Section caption ("Pick a look") in the body.
    fn label(self: *SheetPass, text: []const u8) void {
        if (self.mode == .draw) {
            const chrome = theme.companionChrome();
            queueBoldText(self.state, self.body(self.frame.x, self.y + 4.0 * self.s, self.frame.w, 16.0 * self.s), text, color(chrome.text_muted), SHEET_SMALL_FONT * self.s, self.frame.viewport);
        }
        self.y += SHEET_LABEL_H * self.s;
    }
};

/// Pointer or keyboard highlight shared by every sheet control.
fn sheetControlFill(selected: bool, hovered: bool) [4]f32 {
    const chrome = theme.companionChrome();
    if (selected) return opaqueOver(chrome.surface_deep, chrome.menu_selected);
    if (hovered) return opaqueOver(chrome.surface_deep, chrome.menu_hover);
    return chrome.surface_deep;
}

/// Accent ring outside a focused control (keyboard focus only).
fn renderFocusRing(state: *runtime.AppState, rect: palette.Rect, radius: f32) void {
    const s = companionScale();
    const chrome = theme.companionChrome();
    const width = @max(@round(2.0 * s), 1.0);
    const gap = @max(@round(3.0 * s), width);
    const left = @round(rect.x - gap);
    const top = @round(rect.y - gap);
    const ring: palette.Rect = .{ .x = left, .y = top, .w = @round(rect.x + rect.w + gap) - left, .h = @round(rect.y + rect.h + gap) - top };
    // An outline, not a panel: a panel's stroke fills its whole rect and would
    // hide the control inside the ring.
    state.palette_overlay_batch.rectBorder(state.allocator, ring, color(chrome.accent), radius + gap, width) catch |err| log.warn("failed to queue focus ring: {s}", .{@errorName(err)});
}

/// Clips everything queued since `mark` to `clip` (avatars draw unclipped).
fn clipSince(state: *runtime.AppState, mark: TransformMark, clip: palette.Rect) void {
    const batch = &state.palette_overlay_batch;
    const empty: palette.Rect = .{ .x = clip.x, .y = clip.y, .w = 0.0, .h = 0.0 };
    for (batch.commands.items[mark.commands..]) |*command| {
        command.clip = if (command.clip) |existing| intersectRects(existing, clip) orelse empty else clip;
    }
    for (batch.text_runs.items[mark.runs..]) |*run| {
        run.clip = if (run.clip) |existing| intersectRects(existing, clip) orelse empty else clip;
    }
}

fn sheetPass(state: *runtime.AppState, geometry: Geometry, mode: SheetMode) void {
    const companion = &state.companion_controller;
    var pass: SheetPass = .{ .state = state, .mode = mode, .frame = sheetFrame(geometry), .s = companionScale() };
    if (mode == .hits) {
        companion.sheet.stop_count = 0;
        // The sheet lives in the side panel and is not window-modal: only the
        // panel itself takes clicks (see `handleMouseButton`).
        companion.addHit(geometry.panel, .sheet_body);
    } else {
        // Opaque page over the whole panel; the conversation stays put below.
        const chrome = theme.companionChrome();
        if (companion.expanded or geometry.docked) {
            queueRect(state, geometry.panel, color(surface()));
        } else {
            queuePanel(state, geometry.panel, color(surface()), color(chrome.menu_border), 14.0 * pass.s, 1.0 * pass.s);
        }
    }
    sheetHeader(&pass);
    const mark = transformMark(state);
    pass.y = 6.0 * pass.s;
    switch (companion.menu) {
        .create => createSheetBody(&pass),
        .edit => editSheetBody(&pass),
        else => {},
    }
    pass.y += SHEET_GAP * pass.s;
    if (mode == .hits) {
        companion.sheet.max_scroll = @max(pass.y - pass.frame.viewport.h, 0.0);
        companion.sheet.scroll_y = std.math.clamp(companion.sheet.scroll_y, 0.0, companion.sheet.max_scroll);
    } else {
        clipSince(state, mark, pass.frame.viewport);
        renderSheetEdgeShadows(&pass);
    }
    sheetFooter(&pass);
}

// Sheet header: title and one line of context.
fn sheetHeader(pass: *SheetPass) void {
    if (pass.mode != .draw) return;
    const state = pass.state;
    const s = pass.s;
    const chrome = theme.companionChrome();
    const header = pass.frame.header;
    const companion = &state.companion_controller;
    const title = if (companion.menu == .create) "New companion" else framePrint(state, "Edit {s}", .{companion.identity.name.slice()});
    const subtitle = if (companion.menu == .create) "Lives in Companions · works across your workspaces" else "Changes save as you make them";
    queueBoldText(state, .{ .x = pass.frame.x, .y = header.y + 10.0 * s, .w = pass.frame.w, .h = 20.0 * s }, truncatedText(state, .ui_bold, 15.0 * s, pass.frame.w, title), color(chrome.text), 15.0 * s, header);
    queueText(state, .{ .x = pass.frame.x, .y = header.y + 31.0 * s, .w = pass.frame.w, .h = 16.0 * s }, truncatedText(state, .ui, SHEET_SMALL_FONT * s, pass.frame.w, subtitle), color(chrome.text_subtle), SHEET_SMALL_FONT * s, header);
    queueRect(state, .{ .x = header.x + 1.0 * s, .y = header.y + header.h - 1.0 * s, .w = @max(header.w - 2.0 * s, 0.0), .h = 1.0 * s }, color(hairline()));
}

// Scroll affordance: a thumb on the right edge, plus a hairline and a
// "More below" hint while content continues under the footer.
fn renderSheetEdgeShadows(pass: *SheetPass) void {
    const sheet = pass.sheet();
    if (sheet.max_scroll <= 0.0) return;
    const state = pass.state;
    const s = pass.s;
    const chrome = theme.companionChrome();
    const viewport = pass.frame.viewport;
    const track_h = @max(viewport.h - 8.0 * s, 0.0);
    const content_h = viewport.h + sheet.max_scroll;
    const thumb_h = @max(track_h * viewport.h / content_h, 24.0 * s);
    const thumb_y = viewport.y + 4.0 * s + (track_h - thumb_h) * (sheet.scroll_y / sheet.max_scroll);
    queueRoundedRect(state, .{ .x = viewport.x + viewport.w - 7.0 * s, .y = thumb_y, .w = 4.0 * s, .h = thumb_h }, color(theme.withAlpha(chrome.text_subtle, 150)), 2.0 * s);
    if (sheet.scroll_y < sheet.max_scroll - 1.0) {
        queueRect(state, .{ .x = viewport.x + 1.0 * s, .y = viewport.y + viewport.h - 1.0 * s, .w = @max(viewport.w - 2.0 * s, 0.0), .h = 1.0 * s }, color(hairline()));
        const hint: palette.Rect = .{ .x = viewport.x, .y = viewport.y + viewport.h - 20.0 * s, .w = viewport.w, .h = 18.0 * s };
        const label = "More below ⌄";
        const label_w = text_measure.textWidth(.ui_bold, 10.5 * s, label) + 16.0 * s;
        const pill: palette.Rect = .{ .x = hint.x + (hint.w - label_w) * 0.5, .y = hint.y, .w = label_w, .h = hint.h };
        queuePanel(state, pill, color(chrome.surface_deep), color(hairline()), hint.h * 0.5, 1.0 * s);
        queueCenteredText(state, pill, label, color(chrome.text_muted), 10.5 * s, .ui_bold, viewport);
    }
}

// Sheet footer: the error line and the buttons (Cancel + Meet, or Done).
fn sheetFooter(pass: *SheetPass) void {
    const state = pass.state;
    const s = pass.s;
    const companion = &state.companion_controller;
    const footer = pass.frame.footer;
    const button_y = footer.y + (footer.h - SHEET_BUTTON_H * s) * 0.5;
    const right = pass.frame.x + pass.frame.w;
    const creating = companion.menu == .create;
    const submit_label: []const u8 = if (!creating)
        "Done"
    else if (companion.sheet.submitting)
        "Creating…"
    else blk: {
        const typed = companion_roster.cleanName(name_field.value());
        break :blk if (typed.len > 0) framePrint(state, "Meet {s} →", .{typed}) else "Create";
    };
    const max_submit_w = @max(pass.frame.w * 0.55, 80.0 * s);
    const submit_w = @min(text_measure.textWidth(.ui_bold, SHEET_FONT * s, submit_label) + 28.0 * s, max_submit_w);
    const submit: palette.Rect = .{ .x = right - submit_w, .y = button_y, .w = submit_w, .h = SHEET_BUTTON_H * s };
    const cancel_w = text_measure.textWidth(.ui_bold, SHEET_FONT * s, "Cancel") + 28.0 * s;
    const cancel: palette.Rect = if (creating) .{ .x = submit.x - 8.0 * s - cancel_w, .y = button_y, .w = cancel_w, .h = SHEET_BUTTON_H * s } else .{};
    pass.control(cancel, .sheet_cancel, 0, 0, true);
    pass.control(submit, .sheet_submit, 0, 0, true);
    if (pass.mode != .draw) return;
    const chrome = theme.companionChrome();
    queueRect(state, .{ .x = footer.x + 1.0 * s, .y = footer.y, .w = @max(footer.w - 2.0 * s, 0.0), .h = 1.0 * s }, color(hairline()));
    const error_text = companion.sheet.error_text.slice();
    if (error_text.len > 0) {
        const left_w = @max((if (creating) cancel.x else submit.x) - pass.frame.x - 10.0 * s, 0.0);
        const lines = wrapText(error_text, left_w, .ui, SHEET_SMALL_FONT * s, 2);
        const line_h = SHEET_SMALL_FONT * s * 1.4;
        const top = footer.y + (footer.h - line_h * @as(f32, @floatFromInt(lines.count))) * 0.5;
        for (lines.lines[0..lines.count], 0..) |line, index| {
            queueText(state, .{ .x = pass.frame.x, .y = top + line_h * @as(f32, @floatFromInt(index)), .w = left_w, .h = line_h }, line, color(chrome.danger), SHEET_SMALL_FONT * s, footer);
        }
    }
    if (creating) renderSheetButton(pass, cancel, "Cancel", false, .sheet_cancel);
    renderSheetButton(pass, submit, submit_label, if (creating) state.canSubmitCompanionCreate() else !companion.sheet.submitting, .sheet_submit);
}

fn renderSheetButton(pass: *SheetPass, rect: palette.Rect, label_text: []const u8, primary: bool, action: controller.HitAction) void {
    if (rect.w <= 0.0) return;
    const state = pass.state;
    const s = pass.s;
    const chrome = theme.companionChrome();
    const hovered = pointInRect(rect, state.transcript_controller.palette_mouse_x, state.transcript_controller.palette_mouse_y);
    const fill = if (primary) (if (hovered) chrome.accent_hi else chrome.accent) else sheetControlFill(false, hovered);
    queuePanel(state, rect, color(fill), color(if (primary) fill else chrome.border), rect.h * 0.5, 1.0 * s);
    const text = truncatedText(state, .ui_bold, SHEET_FONT * s, rect.w - 16.0 * s, label_text);
    queueCenteredText(state, rect, text, color(if (primary) chrome.accent_fg else chrome.text), SHEET_FONT * s, .ui_bold, rect);
    if (pass.focused(action, 0)) renderFocusRing(state, rect, rect.h * 0.5);
}

// ---- create sheet body --------------------------------------------------------

fn createSheetBody(pass: *SheetPass) void {
    sheetPreview(pass);
    pass.y += 6.0 * pass.s;
    sheetHomeMachine(pass);
    pass.y += 8.0 * pass.s;
    pass.label("Name it");
    sheetNameRow(pass);
    pass.y += SHEET_GAP * pass.s;
    pass.label("Pick a look");
    sheetLookGrid(pass);
    if (pass.sheet().appearance.look == .cubby) {
        pass.y += SHEET_GAP * pass.s;
        pass.label("Shape");
        sheetShapeGrid(pass);
    }
    pass.y += SHEET_GAP * pass.s;
    pass.label("Color");
    sheetColorPicker(pass);
    pass.y += SHEET_GAP * pass.s;
    pass.label("Harness");
    sheetBrainChips(pass);
    pass.y += SHEET_GAP * pass.s;
    pass.label("Model");
    sheetModelChips(pass);
    sheetEffortSpeed(pass);
    pass.y += SHEET_GAP * pass.s;
    pass.label("How independent?");
    sheetAutonomy(pass);
}

/// Home machine selector near the top of the create sheet:
/// - Single eligible home: compact one-row display ("Home machine · <name>").
/// - Multiple homes: "Home machine" label + keyboard-operable chip row (Tab + arrows + focus ring).
/// - Never silently jumps to another host if the selected home refreshes or disconnects.
fn sheetHomeMachine(pass: *SheetPass) void {
    const state = pass.state;
    const s = pass.s;
    const chrome = theme.companionChrome();
    var homes: [companion_roster.MAX_REMOTE_HOSTS + 2]companion_roster.CreateHome = undefined;
    const count = state.companionCreateHomeChoices(&homes);
    if (count == 0) {
        pass.label("Home machine");
        sheetNote(pass, "No connected home machine available.");
        return;
    }
    const resolved = state.resolveCompanionCreateHome();
    var selected_index: usize = 0;
    for (homes[0..count], 0..) |*h, idx| {
        if (h.host_id.eql(resolved.host_id.slice())) {
            selected_index = idx;
            break;
        }
    }
    if (count == 1) {
        const rect = pass.body(pass.frame.x, pass.y, pass.frame.w, 26.0 * s);
        if (pass.mode == .draw) {
            queuePanel(state, rect, color(chrome.surface_deep), color(if (resolved.can_create) chrome.border else chrome.danger), 7.0 * s, 1.0 * s);
            const text = if (resolved.can_create)
                framePrint(state, "Home machine: {s}", .{resolved.label.slice()})
            else
                framePrint(state, "Home machine: {s} · Unavailable", .{resolved.label.slice()});
            queueBoldText(state, .{ .x = rect.x + 10.0 * s, .y = rect.y + (rect.h - 14.0 * s) * 0.5, .w = rect.w - 20.0 * s, .h = 14.0 * s }, truncatedText(state, .ui_bold, SHEET_SMALL_FONT * s, rect.w - 20.0 * s, text), color(if (resolved.can_create) chrome.text else chrome.danger), SHEET_SMALL_FONT * s, pass.frame.viewport);
        }
        pass.y += rect.h;
    } else {
        pass.label("Home machine");
        var labels: [companion_roster.MAX_REMOTE_HOSTS + 2][]const u8 = undefined;
        for (homes[0..count], 0..) |*h, idx| {
            labels[idx] = if (h.can_create)
                framePrint(state, "{s}", .{h.label.slice()})
            else
                framePrint(state, "{s} (offline)", .{h.label.slice()});
        }
        sheetChipRow(pass, labels[0..count], selected_index, .sheet_home);
    }
    if (!resolved.can_create and !resolved.unavailable_reason.isEmpty()) {
        pass.y += 4.0 * s;
        if (pass.mode == .draw) {
            const reason_text = framePrint(state, "{s}", .{resolved.unavailable_reason.slice()});
            queueText(state, pass.body(pass.frame.x, pass.y, pass.frame.w, 16.0 * s), truncatedText(state, .ui, SHEET_SMALL_FONT * s, pass.frame.w, reason_text), color(chrome.danger), SHEET_SMALL_FONT * s, pass.frame.viewport);
        }
        pass.y += 18.0 * s;
    }
}

// Name field (text_edit.Field) and the Suggest button.
fn sheetNameRow(pass: *SheetPass) void {
    const state = pass.state;
    const s = pass.s;
    const suggest_w = text_measure.textWidth(.ui_bold, SHEET_SMALL_FONT * s, "Suggest") + 22.0 * s;
    const field = pass.body(pass.frame.x, pass.y, @max(pass.frame.w - suggest_w - 8.0 * s, 40.0 * s), SHEET_FIELD_H * s);
    const suggest = pass.body(field.x + field.w + 8.0 * s, pass.y, suggest_w, SHEET_FIELD_H * s);
    pass.y += SHEET_FIELD_H * s;
    pass.control(field, .sheet_name_field, 0, 0, false);
    pass.control(suggest, .sheet_name_suggest, 0, 0, false);
    const font = SHEET_FONT * s;
    name_text_rect = .{ .x = field.x + 10.0 * s, .y = field.y, .w = @max(field.w - 20.0 * s, 0.0), .h = field.h };
    if (pass.mode != .draw) return;
    const chrome = theme.companionChrome();
    const sheet = pass.sheet();
    const active = sheet.focusIs(.sheet_name_field, 0);
    queuePanel(state, field, color(chrome.surface_deep), color(if (active) chrome.accent else chrome.border), 8.0 * s, 1.0 * s);
    const text_h = font * 1.4;
    const text_y = field.y + (field.h - text_h) * 0.5;
    const clip = intersectRects(name_text_rect, pass.frame.viewport) orelse return;
    const value = name_field.value();
    const caret_w = @max(@round(1.0 * s), 1.0);
    const caret_x = namePrefixWidth(value, name_field.cursor, font);
    const visible_w = @max(name_text_rect.w - caret_w, 0.0);
    if (caret_x < name_scroll_x) name_scroll_x = caret_x;
    if (caret_x > name_scroll_x + visible_w) name_scroll_x = caret_x - visible_w;
    if (value.len == 0) {
        name_scroll_x = 0.0;
        queueText(state, .{ .x = name_text_rect.x, .y = text_y, .w = name_text_rect.w, .h = text_h }, "Your companion's name", color(chrome.text_subtle), font, clip);
    } else {
        const total_w = namePrefixWidth(value, value.len, font);
        name_scroll_x = std.math.clamp(name_scroll_x, 0.0, @max(total_w - visible_w, 0.0));
        const origin_x = name_text_rect.x - name_scroll_x;
        if (active) if (name_field.selection()) |range| {
            const x0 = origin_x + namePrefixWidth(value, range.start, font);
            const x1 = origin_x + namePrefixWidth(value, range.end, font);
            queueRect(state, .{ .x = x0, .y = text_y, .w = x1 - x0, .h = text_h }, color(chrome.selection));
        };
        queueText(state, .{ .x = origin_x, .y = text_y, .w = total_w + 1.0, .h = text_h }, value, color(chrome.text), font, clip);
    }
    if (active) queueRect(state, .{ .x = @round(name_text_rect.x - name_scroll_x + caret_x), .y = text_y + 2.0 * s, .w = caret_w, .h = text_h - 4.0 * s }, color(chrome.text));
    if (pass.focused(.sheet_name_field, 0)) renderFocusRing(state, field, 8.0 * s);
    renderSheetChip(pass, suggest, "Suggest", false, .sheet_name_suggest, 0);
}

fn namePrefixWidth(text: []const u8, end: usize, font: f32) f32 {
    if (end == 0) return 0.0;
    return text_measure.textPrefixWidth(.ui, text, font, @min(end, text.len));
}

fn nameMeasurePrefix(font: f32, text: []const u8, end: usize) f32 {
    return text_measure.textPrefixWidth(.ui, text, font, end);
}

fn nameOffsetAt(x: f32) usize {
    return text_edit.offsetAtX(name_field.value(), x - name_text_rect.x + name_scroll_x, SHEET_FONT * companionScale(), nameMeasurePrefix);
}

/// Rounded chip (tab, brain, Suggest) with selection, hover, and focus.
fn renderSheetChip(pass: *SheetPass, rect: palette.Rect, text: []const u8, selected: bool, action: controller.HitAction, identity: usize) void {
    const state = pass.state;
    const s = pass.s;
    const chrome = theme.companionChrome();
    queuePanel(state, rect, color(sheetControlFill(selected, pass.hovered(rect))), color(if (selected) chrome.accent else chrome.border), @min(rect.h * 0.5, 14.0 * s), 1.0 * s);
    queueCenteredText(state, rect, truncatedText(state, .ui_bold, SHEET_SMALL_FONT * s, rect.w - 12.0 * s, text), color(if (selected) chrome.text else chrome.text_muted), SHEET_SMALL_FONT * s, .ui_bold, pass.frame.viewport);
    if (pass.focused(action, identity)) renderFocusRing(state, rect, @min(rect.h * 0.5, 14.0 * s));
}

/// Chips laid out left to right, wrapping; a tab list with one stop.
fn sheetChipRow(pass: *SheetPass, labels: []const []const u8, selected: usize, action: controller.HitAction) void {
    const s = pass.s;
    var x = pass.frame.x;
    var row_y = pass.y;
    for (labels, 0..) |text, index| {
        const w = @min(text_measure.textWidth(.ui_bold, SHEET_SMALL_FONT * s, text) + 24.0 * s, pass.frame.w);
        if (x + w > pass.frame.x + pass.frame.w and x > pass.frame.x) {
            x = pass.frame.x;
            row_y += SHEET_CHIP_H * s + 6.0 * s;
        }
        const rect = pass.body(x, row_y, w, SHEET_CHIP_H * s);
        // A tab list: one stop on the chosen chip; arrows move the choice.
        pass.control(rect, action, index, if (index == selected) 0 else null, false);
        if (pass.mode == .draw) renderSheetChip(pass, rect, text, index == selected, action, if (index == selected) 0 else std.math.maxInt(usize));
        x += w + 6.0 * s;
    }
    pass.y = row_y + SHEET_CHIP_H * s;
}

fn sheetRetryChip(pass: *SheetPass) void {
    const s = pass.s;
    pass.y += 4.0 * s;
    const w = text_measure.textWidth(.ui_bold, SHEET_SMALL_FONT * s, "Try again") + 24.0 * s;
    const rect = pass.body(pass.frame.x, pass.y, @min(w, pass.frame.w), SHEET_CHIP_H * s);
    pass.control(rect, .sheet_catalog_retry, 0, 0, false);
    if (pass.mode == .draw) renderSheetChip(pass, rect, "Try again", false, .sheet_catalog_retry, 0);
    pass.y += SHEET_CHIP_H * s;
}

/// Real harnesses only (R1), bound to the selected Home machine.
fn sheetBrainChips(pass: *SheetPass) void {
    const state = pass.state;
    const companion = &state.companion_controller;
    const home = state.resolveCompanionCreateHome();
    if (home.is_remote) {
        const cat = &state.remote_companion_sync.create_catalog;
        if (!home.can_create) {
            sheetNote(pass, "Reconnect the selected home machine to load its harnesses.");
            return;
        }
        if (cat.loading and cat.provider_count == 0) {
            sheetNote(pass, "Loading harnesses from selected home machine…");
            return;
        }
        const matches_host = cat.host_id.eql(home.host_id.slice());
        if (!matches_host or cat.provider_count == 0) {
            const msg = if (matches_host and !cat.error_message.isEmpty()) cat.error_message.slice() else "No harness is available on the selected home machine.";
            sheetNote(pass, msg);
            if (!cat.loading and (!matches_host or !cat.error_message.isEmpty())) sheetRetryChip(pass);
            return;
        }
        var labels: [@import("../state/remote_companion_sync.zig").MAX_REMOTE_PROVIDERS][]const u8 = undefined;
        for (cat.providers[0..cat.provider_count], 0..) |*p, idx| labels[idx] = p.label.slice();
        sheetChipRow(pass, labels[0..cat.provider_count], @min(companion.sheet.brain, cat.provider_count - 1), .sheet_brain);
        return;
    }
    var labels: [controller.MAX_BRAIN_PROVIDERS][]const u8 = undefined;
    const count = companion.brain_provider_count;
    if (count == 0) {
        sheetNote(pass, "No harness is connected yet. Sign in from Settings → Providers.");
        return;
    }
    for (companion.brain_providers[0..count], 0..) |*provider, index| labels[index] = provider.label.slice();
    sheetChipRow(pass, labels[0..count], @min(companion.sheet.brain, count - 1), .sheet_brain);
}

/// The chosen harness's models on the selected Home machine.
fn sheetModelChips(pass: *SheetPass) void {
    const state = pass.state;
    const home = state.resolveCompanionCreateHome();
    if (home.is_remote) {
        const cat = &state.remote_companion_sync.create_catalog;
        if (!home.can_create or !cat.host_id.eql(home.host_id.slice()) or cat.provider_count == 0) {
            sheetNote(pass, "Pick a harness to choose its model.");
            return;
        }
        const p_idx = @min(pass.sheet().brain, cat.provider_count - 1);
        const pid = cat.providers[p_idx].id.slice();
        const remote_sync = @import("../state/remote_companion_sync.zig");
        const count = cat.modelCountForProvider(pid);
        if (count == 0) {
            if (cat.loading) {
                sheetNote(pass, "Loading models from selected home machine…");
            } else if (std.mem.eql(u8, pid, "opencode") and !cat.opencode_error.isEmpty()) {
                sheetNote(pass, cat.opencode_error.slice());
                sheetRetryChip(pass);
            } else if (!cat.error_message.isEmpty()) {
                sheetNote(pass, cat.error_message.slice());
                sheetRetryChip(pass);
            } else {
                sheetNote(pass, "No models available for this harness.");
            }
            return;
        }
        var labels: [remote_sync.MAX_REMOTE_MODELS][]const u8 = undefined;
        const shown = @min(count, labels.len);
        for (0..shown) |idx| {
            const m = cat.modelForProviderAt(pid, idx) orelse break;
            labels[idx] = framePrint(state, "{s}", .{m.label.slice()});
        }
        sheetChipRow(pass, labels[0..shown], @min(pass.sheet().model, shown - 1), .sheet_model);
        if (count > shown or cat.models_truncated) {
            pass.y += 4.0 * pass.s;
            sheetNote(pass, "Showing a partial list of models from that computer.");
        }
        return;
    }
    // Follows the harness chips: no harness listed, no models either.
    const options = if (state.companion_controller.brain_provider_count > 0) state.companionSheetModelOptions() else &.{};
    if (options.len == 0) {
        sheetNote(pass, "Pick a harness to choose its model.");
        return;
    }
    const shown = @min(options.len, MAX_SHEET_MODELS);
    var labels: [MAX_SHEET_MODELS][]const u8 = undefined;
    for (options[0..shown], 0..) |option, index| labels[index] = option.label;
    sheetChipRow(pass, labels[0..shown], @min(pass.sheet().model, shown - 1), .sheet_model);
    if (options.len > shown) {
        pass.y += 4.0 * pass.s;
        sheetNote(pass, "Showing a partial list of models.");
    }
}

/// R3: Effort and Speed after the model, when the harness and model offer
/// them (the chat composer's levels and Fast toggle, same defaults).
fn sheetEffortSpeed(pass: *SheetPass) void {
    const state = pass.state;
    if (state.resolveCompanionCreateHome().is_remote) return;
    if (state.companion_controller.brain_provider_count == 0) return;
    var levels: [runtime.AppState.MAX_COMPANION_REASONING_LEVELS]runtime.AppState.CompanionReasoningLevel = undefined;
    const count = state.companionSheetEffortLevels(&levels);
    if (count > 0) {
        pass.y += SHEET_GAP * pass.s;
        pass.label("Effort");
        var labels: [runtime.AppState.MAX_COMPANION_REASONING_LEVELS][]const u8 = undefined;
        for (levels[0..count], 0..) |level, index| labels[index] = level.label;
        sheetChipRow(pass, labels[0..count], @min(pass.sheet().effort, count - 1), .sheet_effort);
    }
    if (state.companionSheetFastSupported()) {
        pass.y += SHEET_GAP * pass.s;
        pass.label("Speed");
        sheetChipRow(pass, &.{ "Standard", "Fast" }, if (pass.sheet().fast) 1 else 0, .sheet_speed);
    }
}

/// One muted line in the body.
fn sheetNote(pass: *SheetPass, text: []const u8) void {
    const s = pass.s;
    if (pass.mode == .draw) {
        const chrome = theme.companionChrome();
        queueText(pass.state, pass.body(pass.frame.x, pass.y, pass.frame.w, 16.0 * s), truncatedText(pass.state, .ui, SHEET_SMALL_FONT * s, pass.frame.w, text), color(chrome.text_subtle), SHEET_SMALL_FONT * s, pass.frame.viewport);
    }
    pass.y += 18.0 * s;
}

// Three equal segments: label plus a one-line description.
fn sheetAutonomy(pass: *SheetPass) void {
    const state = pass.state;
    const s = pass.s;
    const chrome = theme.companionChrome();
    const gap = 6.0 * s;
    const segment_w = (pass.frame.w - gap * 2.0) / 3.0;
    const segment_h = 56.0 * s;
    const current = pass.sheet().autonomy;
    for (companion_roster.Autonomy.all, 0..) |autonomy, index| {
        const rect = pass.body(pass.frame.x + @as(f32, @floatFromInt(index)) * (segment_w + gap), pass.y, segment_w, segment_h);
        const selected = autonomy == current;
        pass.control(rect, .sheet_autonomy, index, if (selected) 0 else null, false);
        if (pass.mode != .draw) continue;
        queuePanel(state, rect, color(sheetControlFill(selected, pass.hovered(rect))), color(if (selected) chrome.accent else chrome.border), 9.0 * s, 1.0 * s);
        queueBoldText(state, .{ .x = rect.x + 8.0 * s, .y = rect.y + 6.0 * s, .w = rect.w - 16.0 * s, .h = 17.0 * s }, autonomy.label(), color(chrome.text), SHEET_FONT * s, rect);
        const lines = wrapText(autonomy.tagline(), rect.w - 16.0 * s, .ui, 10.0 * s, 2);
        for (lines.lines[0..lines.count], 0..) |line, line_index| {
            queueText(state, .{ .x = rect.x + 8.0 * s, .y = rect.y + 24.0 * s + @as(f32, @floatFromInt(line_index)) * 13.0 * s, .w = rect.w - 16.0 * s, .h = 13.0 * s }, line, color(chrome.text_muted), 10.0 * s, rect);
        }
        if (pass.focused(.sheet_autonomy, 0) and selected) renderFocusRing(state, rect, 9.0 * s);
    }
    pass.y += segment_h;
}

// ---- shared pickers -----------------------------------------------------------

fn gridCell(pass: *SheetPass, columns: usize, index: usize, cell_h: f32) palette.Rect {
    const s = pass.s;
    const gap = 6.0 * s;
    const cols: f32 = @floatFromInt(columns);
    const cell_w = (pass.frame.w - gap * (cols - 1.0)) / cols;
    const column: f32 = @floatFromInt(index % columns);
    const row: f32 = @floatFromInt(index / columns);
    return pass.body(pass.frame.x + column * (cell_w + gap), pass.y + row * (cell_h + gap), cell_w, cell_h);
}

fn gridHeight(pass: *const SheetPass, count: usize, columns: usize, cell_h: f32) f32 {
    const rows: f32 = @floatFromInt((count + columns - 1) / columns);
    return rows * cell_h + (rows - 1.0) * 6.0 * pass.s;
}

/// One look or shape cell: the avatar above its name.
fn renderAvatarCell(pass: *SheetPass, rect: palette.Rect, appearance: companion_roster.Appearance, text: []const u8, selected: bool, action: controller.HitAction) void {
    const state = pass.state;
    const s = pass.s;
    const chrome = theme.companionChrome();
    queuePanel(state, rect, color(sheetControlFill(selected, pass.hovered(rect))), color(if (selected) chrome.text_muted else hairline()), 10.0 * s, if (selected) 2.0 * s else 1.0 * s);
    const label_h = 15.0 * s;
    const slot: palette.Rect = .{ .x = rect.x + 6.0 * s, .y = rect.y + 5.0 * s, .w = rect.w - 12.0 * s, .h = @max(rect.h - label_h - 10.0 * s, 0.0) };
    drawAvatarWith(state, avatarInSlot(slot, appearance.look), .{ .pose = .idle, .show_approval = false, .show_failure = false }, appearance, .{ .thumbnail = true, .clip = pass.frame.viewport });
    queueCenteredText(state, .{ .x = rect.x, .y = rect.y + rect.h - label_h - 3.0 * s, .w = rect.w, .h = label_h }, text, color(if (selected) chrome.text else chrome.text_subtle), 10.0 * s, .ui_bold, rect);
    if (selected and pass.focused(action, 0)) renderFocusRing(state, rect, 10.0 * s);
}

fn sheetLookGrid(pass: *SheetPass) void {
    const current = pass.sheet().appearance;
    const cell_h = 64.0 * pass.s;
    for (companion_roster.Look.all, 0..) |look, index| {
        const rect = gridCell(pass, LOOK_COLUMNS, index, cell_h);
        const selected = look == current.look;
        pass.control(rect, .sheet_look, index, if (selected) 0 else null, false);
        if (pass.mode == .draw) renderAvatarCell(pass, rect, .{ .look = look, .shape = current.shape, .color = current.color }, look.label(), selected, .sheet_look);
    }
    pass.y += gridHeight(pass, companion_roster.Look.all.len, LOOK_COLUMNS, cell_h);
}

fn sheetShapeGrid(pass: *SheetPass) void {
    const current = pass.sheet().appearance;
    const cell_h = 60.0 * pass.s;
    for (companion_roster.Shape.all, 0..) |shape, index| {
        const rect = gridCell(pass, SHAPE_COLUMNS, index, cell_h);
        const selected = shape == current.shape;
        pass.control(rect, .sheet_shape, index, if (selected) 0 else null, false);
        if (pass.mode == .draw) renderAvatarCell(pass, rect, .{ .look = .cubby, .shape = shape, .color = current.color }, shape.label(), selected, .sheet_shape);
    }
    pass.y += gridHeight(pass, companion_roster.Shape.all.len, SHAPE_COLUMNS, cell_h);
}

/// Index of a color in the picker: 0 Auto, 1 Original, 2.. swatches.
fn colorChoiceIndex(color_mode: companion_roster.Color) ?usize {
    return switch (color_mode) {
        .auto => 0,
        .original => 1,
        .hex => for (0..companion_roster.Color.SWATCHES.len) |index| {
            if (companion_roster.Color.swatch(index).?.eql(color_mode)) break index + 2;
        } else null,
    };
}

fn colorChoice(index: usize) ?companion_roster.Color {
    return switch (index) {
        0 => .auto,
        1 => .original,
        else => companion_roster.Color.swatch(index - 2),
    };
}

fn colorFill(rgb: [3]u8) [4]f32 {
    return .{ @as(f32, @floatFromInt(rgb[0])) / 255.0, @as(f32, @floatFromInt(rgb[1])) / 255.0, @as(f32, @floatFromInt(rgb[2])) / 255.0, 1.0 };
}

// Color row: Auto (follows the theme), Original, the swatches, and Reset.
fn sheetColorPicker(pass: *SheetPass) void {
    const state = pass.state;
    const s = pass.s;
    const chrome = theme.companionChrome();
    const match_theme = state.app_config.companion_match_theme_colors;
    const caption = if (match_theme)
        "Auto follows your theme. Original keeps Verde's own colors."
    else
        "Theme matching is off in Settings, so Auto uses Original.";
    const caption_lines = wrapText(caption, pass.frame.w, .ui, SHEET_SMALL_FONT * s, 2);
    if (pass.mode == .draw) {
        for (caption_lines.lines[0..caption_lines.count], 0..) |line, index| {
            queueText(state, pass.body(pass.frame.x, pass.y + @as(f32, @floatFromInt(index)) * 16.0 * s, pass.frame.w, 16.0 * s), line, color(chrome.text_subtle), SHEET_SMALL_FONT * s, pass.frame.viewport);
        }
    }
    pass.y += @as(f32, @floatFromInt(caption_lines.count)) * 16.0 * s + 8.0 * s;
    const current = pass.sheet().appearance.color;
    const selected_index = colorChoiceIndex(current);
    const cols: f32 = @floatFromInt(COLOR_COLUMNS);
    const cell_w = pass.frame.w / cols;
    const size = @min(SWATCH_SIZE * s, cell_w - 8.0 * s);
    const row_h = size + 12.0 * s;
    for (0..COLOR_CHOICES) |index| {
        const column: f32 = @floatFromInt(index % COLOR_COLUMNS);
        const row: f32 = @floatFromInt(index / COLOR_COLUMNS);
        const rect = pass.body(pass.frame.x + column * cell_w + (cell_w - size) * 0.5, pass.y + row * row_h + 6.0 * s, size, size);
        const selected = selected_index != null and selected_index.? == index;
        const stop: ?usize = if (selected or (selected_index == null and index == 0)) 0 else null;
        pass.control(rect, .sheet_color, index, stop, false);
        if (pass.mode != .draw) continue;
        const fill: [4]f32 = switch (index) {
            0 => chrome.accent,
            1 => ORIGINAL_SWATCH_FILL,
            else => colorFill(colorChoice(index).?.hex),
        };
        queuePanel(state, rect, color(fill), color(hairline()), size * 0.5, 1.0 * s);
        if (index < 2) queueCenteredText(state, rect, if (index == 0) "A" else "O", color(if (index == 0) chrome.accent_fg else .{ 0.07, 0.07, 0.07, 1.0 }), 10.0 * s, .ui_bold, pass.frame.viewport);
        if (selected) {
            const ring_gap = 3.0 * s;
            queuePanel(state, .{ .x = rect.x - ring_gap, .y = rect.y - ring_gap, .w = rect.w + ring_gap * 2.0, .h = rect.h + ring_gap * 2.0 }, color(.{ 0.0, 0.0, 0.0, 0.0 }), color(chrome.text_muted), size * 0.5 + ring_gap, 2.0 * s);
        }
        if (stop != null and pass.focused(.sheet_color, 0)) renderFocusRing(state, .{ .x = rect.x - 3.0 * s, .y = rect.y - 3.0 * s, .w = rect.w + 6.0 * s, .h = rect.h + 6.0 * s }, size * 0.5 + 3.0 * s);
    }
    pass.y += @as(f32, @floatFromInt((COLOR_CHOICES + COLOR_COLUMNS - 1) / COLOR_COLUMNS)) * row_h + 6.0 * s;
    const reset_label = "Reset to default (Auto)";
    const reset = pass.body(pass.frame.x, pass.y, text_measure.textWidth(.ui_bold, SHEET_SMALL_FONT * s, reset_label) + 8.0 * s, 22.0 * s);
    pass.control(reset, .sheet_color_reset, 0, 0, false);
    if (pass.mode == .draw) {
        queueBoldText(state, .{ .x = reset.x + 4.0 * s, .y = reset.y + 3.0 * s, .w = reset.w, .h = 16.0 * s }, reset_label, color(if (pass.hovered(reset)) chrome.accent_hi else chrome.accent), SHEET_SMALL_FONT * s, pass.frame.viewport);
        if (pass.focused(.sheet_color_reset, 0)) renderFocusRing(state, reset, 4.0 * s);
    }
    pass.y += reset.h;
}

// ---- edit sheet body ----------------------------------------------------------

fn sheetTabVisible(tab: controller.SheetTab, look: companion_roster.Look) bool {
    return tab != .shape or look == .cubby;
}

/// Live preview and what it is wearing (look, shape, color).
fn sheetPreview(pass: *SheetPass) void {
    const state = pass.state;
    const s = pass.s;
    const chrome = theme.companionChrome();
    const appearance = pass.sheet().appearance;
    const preview = pass.body(pass.frame.x, pass.y, pass.frame.w, SHEET_PREVIEW_H * s);
    pass.y += SHEET_PREVIEW_H * s;
    const color_text: []const u8 = switch (appearance.color) {
        .auto => if (state.app_config.companion_match_theme_colors) "Auto · follows theme" else "Auto · Original (theme matching off)",
        .original => "Original colors",
        .hex => blk: {
            var buffer: [7]u8 = undefined;
            break :blk framePrint(state, "Custom {s}", .{appearance.color.format(&buffer)});
        },
    };
    const caption = if (appearance.look == .cubby)
        framePrint(state, "{s} · {s} · {s}", .{ appearance.look.label(), appearance.shape.label(), color_text })
    else
        framePrint(state, "{s} · {s}", .{ appearance.look.label(), color_text });
    if (pass.mode == .draw) {
        drawAvatarWith(state, avatarInSlot(preview, appearance.look), state.companion_controller.visualState(), appearance, .{ .clip = pass.frame.viewport });
        queueCenteredText(state, pass.body(pass.frame.x, pass.y + 2.0 * s, pass.frame.w, 16.0 * s), caption, color(chrome.text_subtle), SHEET_SMALL_FONT * s, .ui, pass.frame.viewport);
    }
    pass.y += 24.0 * s;
}

fn editSheetBody(pass: *SheetPass) void {
    const state = pass.state;
    const s = pass.s;
    const chrome = theme.companionChrome();
    const sheet = pass.sheet();
    const appearance = sheet.appearance;
    if (!sheetTabVisible(sheet.tab, appearance.look)) sheet.tab = .look;

    sheetPreview(pass);

    // Tab strip, centered: one stop, arrows switch tabs.
    var tabs: [4]controller.SheetTab = undefined;
    var tab_count: usize = 0;
    for (std.enums.values(controller.SheetTab)) |tab| if (sheetTabVisible(tab, appearance.look)) {
        tabs[tab_count] = tab;
        tab_count += 1;
    };
    var total_w: f32 = 0.0;
    for (tabs[0..tab_count]) |tab| total_w += text_measure.textWidth(.ui_bold, SHEET_SMALL_FONT * s, tab.label()) + 24.0 * s + 6.0 * s;
    var x = pass.frame.x + @max((pass.frame.w - total_w + 6.0 * s) * 0.5, 0.0);
    for (tabs[0..tab_count]) |tab| {
        const w = text_measure.textWidth(.ui_bold, SHEET_SMALL_FONT * s, tab.label()) + 24.0 * s;
        const rect = pass.body(x, pass.y, w, SHEET_CHIP_H * s);
        const selected = tab == sheet.tab;
        pass.control(rect, .sheet_tab, @backingInt(tab), if (selected) 0 else null, false);
        if (pass.mode == .draw) renderSheetChip(pass, rect, tab.label(), selected, .sheet_tab, if (selected) 0 else std.math.maxInt(usize));
        x += w + 6.0 * s;
    }
    pass.y += SHEET_CHIP_H * s + SHEET_GAP * s;

    switch (sheet.tab) {
        .look => {
            sheetLookGrid(pass);
            if (appearance.look != .cubby) {
                pass.y += 8.0 * s;
                if (pass.mode == .draw) queueText(state, pass.body(pass.frame.x, pass.y, pass.frame.w, 16.0 * s), "Shapes are only offered for the Cubby look.", color(chrome.text_subtle), SHEET_SMALL_FONT * s, pass.frame.viewport);
                pass.y += 16.0 * s;
            }
        },
        .shape => sheetShapeGrid(pass),
        .color => sheetColorPicker(pass),
        .reach => sheetReach(pass),
    }
}

/// "May create routines freely" (also in ⚙︎); no budget UI on desktop (R4).
fn sheetBudgetRows(pass: *SheetPass) void {
    const s = pass.s;
    pass.y += 10.0 * s;
    const freely = pass.body(pass.frame.x, pass.y, pass.frame.w, 30.0 * s);
    pass.control(freely, .routines_freely, 0, 0, false);
    if (pass.mode == .draw) {
        renderBudgetAndFreely(pass.state, .{}, .{}, freely, pass.frame.viewport);
        if (pass.focused(.routines_freely, 0)) renderFocusRing(pass.state, freely, 7.0 * s);
    }
    pass.y += 36.0 * s;
}

// "Works across": All workspaces (default) or Only selected + checklist.
fn sheetReach(pass: *SheetPass) void {
    const state = pass.state;
    const s = pass.s;
    const chrome = theme.companionChrome();
    const companion = state.companion_roster.activeConst() orelse return;
    const options = [_][]const u8{ "All workspaces (new ones too)", "Only selected…" };
    const current: usize = if (companion.scope == .all) 0 else 1;
    for (options, 0..) |text, index| {
        const rect = pass.body(pass.frame.x, pass.y, pass.frame.w, SHEET_ROW_H * s);
        pass.y += SHEET_ROW_H * s + 4.0 * s;
        const selected = index == current;
        pass.control(rect, .sheet_scope, index, if (selected) 0 else null, false);
        if (pass.mode != .draw) continue;
        queuePanel(state, rect, color(sheetControlFill(selected, pass.hovered(rect))), color(if (selected) chrome.accent else chrome.border), 8.0 * s, 1.0 * s);
        const dot = 14.0 * s;
        const dot_rect: palette.Rect = .{ .x = rect.x + 10.0 * s, .y = rect.y + (rect.h - dot) * 0.5, .w = dot, .h = dot };
        queuePanel(state, dot_rect, color(chrome.surface_deep), color(if (selected) chrome.accent else chrome.text_subtle), dot * 0.5, 1.5 * s);
        if (selected) queueRoundedRect(state, .{ .x = dot_rect.x + 3.5 * s, .y = dot_rect.y + 3.5 * s, .w = dot - 7.0 * s, .h = dot - 7.0 * s }, color(chrome.accent), (dot - 7.0 * s) * 0.5);
        queueText(state, .{ .x = dot_rect.x + dot + 10.0 * s, .y = rect.y + (rect.h - 17.0 * s) * 0.5, .w = rect.w - dot - 30.0 * s, .h = 17.0 * s }, text, color(chrome.text), SHEET_FONT * s, rect);
        if (selected and pass.focused(.sheet_scope, 0)) renderFocusRing(state, rect, 8.0 * s);
    }
    sheetBudgetRows(pass);
    if (companion.scope != .selected) return;
    const sheet = pass.sheet();
    pass.y += 6.0 * s;
    if (sheet.workspace_count == 0) {
        if (pass.mode == .draw) queueText(state, pass.body(pass.frame.x, pass.y, pass.frame.w, 16.0 * s), "No workspaces yet. Open one from the sidebar.", color(chrome.text_subtle), SHEET_SMALL_FONT * s, pass.frame.viewport);
        pass.y += 16.0 * s;
        return;
    }
    if (companion.scope_workspace_count == 0 and pass.mode == .draw) {
        queueText(state, pass.body(pass.frame.x, pass.y, pass.frame.w, 16.0 * s), "Check the workspaces it may work in.", color(chrome.warning), SHEET_SMALL_FONT * s, pass.frame.viewport);
    }
    pass.y += 20.0 * s;
    for (sheet.workspaces[0..sheet.workspace_count], 0..) |*workspace, index| {
        const rect = pass.body(pass.frame.x, pass.y, pass.frame.w, 30.0 * s);
        pass.y += 30.0 * s + 2.0 * s;
        // Checkboxes are independent, so each is its own stop.
        pass.control(rect, .sheet_scope_workspace, index, index, false);
        if (pass.mode != .draw) continue;
        const checked = companion.scopeIncludes(workspace.id.slice());
        if (pass.hovered(rect)) queueRoundedRect(state, rect, color(opaqueOver(surface(), chrome.menu_hover)), 7.0 * s);
        const box = 15.0 * s;
        const box_rect: palette.Rect = .{ .x = rect.x + 8.0 * s, .y = rect.y + (rect.h - box) * 0.5, .w = box, .h = box };
        queuePanel(state, box_rect, color(if (checked) chrome.accent else chrome.surface_deep), color(if (checked) chrome.accent else chrome.text_subtle), 4.0 * s, 1.5 * s);
        if (checked) queueCenteredText(state, box_rect, "✓", color(chrome.accent_fg), 10.5 * s, .ui_bold, rect);
        const text_w = rect.w - box - 28.0 * s;
        queueText(state, .{ .x = box_rect.x + box + 10.0 * s, .y = rect.y + (rect.h - 17.0 * s) * 0.5, .w = text_w, .h = 17.0 * s }, truncatedText(state, .ui, SHEET_FONT * s, text_w, workspace.label.slice()), color(chrome.text), SHEET_FONT * s, rect);
        if (pass.focused(.sheet_scope_workspace, index)) renderFocusRing(state, rect, 7.0 * s);
    }
}

// ---- sheet input --------------------------------------------------------------

/// Opens the create sheet with an empty name field focused and a freshly
/// shuffled suggestion deck.
pub fn openCreateSheet(state: *runtime.AppState) void {
    state.createCompanion();
    if (state.companion_controller.menu != .create) return;
    rules_panel.blurField();
    memory_panel.blur();
    skills_panel.blur();
    if (state.composer_controller.focused) state.blurPaletteComposer();
    name_field.clear();
    name_dragging = false;
    name_scroll_x = 0.0;
    name_suggestions.reset();
    state.companion_controller.sheet.focus = .{ .action = .sheet_name_field, .rect = .{} };
    state.markDirty();
}

pub fn openEditSheet(state: *runtime.AppState) void {
    state.editActiveCompanion();
    rules_panel.blurField();
    memory_panel.blur();
    skills_panel.blur();
    name_dragging = false;
}

/// Pointer press on a sheet control: moves focus there (no ring) and runs
/// the control's action.
fn handleSheetPress(state: *runtime.AppState, x: f32, action: controller.HitAction, index: usize, clicks: u8) void {
    const sheet = &state.companion_controller.sheet;
    sheet.focus_visible = false;
    switch (action) {
        .sheet_backdrop, .sheet_body => {
            sheet.focus = null;
            return;
        },
        .sheet_name_field => {
            sheet.focus = .{ .action = .sheet_name_field, .rect = .{} };
            const offset = nameOffsetAt(x);
            if (clicks >= 3) {
                name_field.selectAll();
            } else if (clicks == 2) {
                name_field.selectWordAt(offset);
            } else {
                name_field.moveTo(offset, false);
                name_field.anchor = offset;
                name_dragging = true;
            }
            state.markDirty();
            return;
        },
        else => {},
    }
    const grouped = switch (action) {
        .sheet_home, .sheet_tab, .sheet_look, .sheet_shape, .sheet_color, .sheet_scope, .sheet_brain, .sheet_model, .sheet_effort, .sheet_speed, .sheet_autonomy => true,
        else => false,
    };
    sheet.focus = .{ .action = action, .index = if (grouped) 0 else index, .rect = .{} };
    activateSheetControl(state, action, index);
}

/// What a click or Enter/Space does on a sheet control. Grouped choices take
/// the choice index.
fn activateSheetControl(state: *runtime.AppState, action: controller.HitAction, index: usize) void {
    const companion = &state.companion_controller;
    const sheet = &companion.sheet;
    const editing = companion.menu == .edit;
    switch (action) {
        .sheet_home => {
            if (sheet.submitting) return;
            var homes: [companion_roster.MAX_REMOTE_HOSTS + 2]companion_roster.CreateHome = undefined;
            const count = state.companionCreateHomeChoices(&homes);
            if (index < count) {
                if (!homes[index].is_remote) state.remote_companion_sync.clearCreateCatalog(state.runtime_service);
                state.selectCompanionCreateHome(homes[index].host_id.slice(), homes[index].label.slice());
            }
        },
        .sheet_catalog_retry => {
            const home = state.resolveCompanionCreateHome();
            if (home.is_remote and home.can_create) if (state.runtime_service) |service| {
                sheet.error_text.set("");
                state.remote_companion_sync.fetchCreateCatalog(service, home.host_id.slice());
            };
        },
        .sheet_name_suggest => suggestName(state),
        .sheet_tab => if (index < std.enums.values(controller.SheetTab).len) {
            sheet.tab = @fromBackingInt(@intCast(index));
            sheet.scroll_y = 0.0;
        },
        .sheet_look => if (index < companion_roster.Look.all.len) {
            var next = sheet.appearance;
            next.look = companion_roster.Look.all[index];
            applySheetAppearance(state, next, editing);
        },
        .sheet_shape => if (index < companion_roster.Shape.all.len) {
            var next = sheet.appearance;
            next.shape = companion_roster.Shape.all[index];
            applySheetAppearance(state, next, editing);
        },
        .sheet_color => if (colorChoice(index)) |choice| {
            var next = sheet.appearance;
            next.color = choice;
            applySheetAppearance(state, next, editing);
        },
        .sheet_color_reset => {
            var next = sheet.appearance;
            next.color = .auto;
            applySheetAppearance(state, next, editing);
        },
        // 0 = All, 1 = Only selected, 2 = "Include new workspaces automatically" (All).
        .sheet_scope => state.setActiveCompanionScope(if (index == 1) .selected else .all),
        .sheet_scope_workspace => state.toggleActiveCompanionScopeWorkspace(index),
        .sheet_brain => {
            const home = state.resolveCompanionCreateHome();
            if (home.is_remote) {
                const cat = &state.remote_companion_sync.create_catalog;
                if (index < cat.provider_count and index != sheet.brain) {
                    sheet.brain = index;
                    sheet.model = 0;
                }
            } else if (index < companion.brain_provider_count and index != sheet.brain) {
                sheet.brain = index;
                // A new harness re-defaults the model.
                state.resetCompanionSheetModel();
            }
        },
        .sheet_model => {
            const home = state.resolveCompanionCreateHome();
            if (home.is_remote) {
                const cat = &state.remote_companion_sync.create_catalog;
                if (cat.provider_count > 0) {
                    const count = cat.modelCountForProvider(cat.providers[@min(sheet.brain, cat.provider_count - 1)].id.slice());
                    if (index < count and index != sheet.model) sheet.model = index;
                }
            } else if (index < state.companionSheetModelOptions().len and index != sheet.model) {
                sheet.model = index;
                // A new model re-defaults effort and speed.
                state.resetCompanionSheetEffort();
            }
        },
        .sheet_effort => sheet.effort = index,
        .sheet_speed => sheet.fast = index == 1,
        .sheet_autonomy => if (index < companion_roster.Autonomy.all.len) {
            sheet.autonomy = companion_roster.Autonomy.all[index];
        },
        .sheet_cancel => cancelSheet(state),
        .budget_step => state.stepActiveCompanionBudget(index == 1),
        .routines_freely => state.toggleActiveCompanionRoutinesFreely(),
        .sheet_submit => if (editing)
            companion.closeMenu()
        else blk: {
            const home = state.resolveCompanionCreateHome();
            const cleaned = companion_roster.cleanName(name_field.value());
            if (home.is_remote and state.remote_companion_sync.createAnswerUncertain(home.host_id.slice(), cleaned)) {
                sheet.error_text.set("Connection to selected home machine was lost before it answered. Wait a moment to check if it was created before trying again.");
                break :blk;
            }
            state.submitCompanionCreate(name_field.value());
        },
        else => {},
    }
    state.markDirty();
}

fn applySheetAppearance(state: *runtime.AppState, next: companion_roster.Appearance, editing: bool) void {
    if (editing) {
        state.setActiveCompanionAppearance(next);
    } else {
        state.companion_controller.sheet.appearance = next;
    }
}

/// Closes the create sheet. With no companion at all there is nothing else
/// to show, so the panel closes too.
fn cancelSheet(state: *runtime.AppState) void {
    const companion = &state.companion_controller;
    const creating = companion.menu == .create;
    if (creating) state.remote_companion_sync.cancelCreateSheet(state);
    companion.closeMenu();
    if (creating and state.companion_roster.loaded and state.companion_roster.count == 0) {
        companion.collapse();
        state.restoreChatFocusAfterCompanion();
    }
}

/// Dice: the next shuffled suggested name not already taken.
fn suggestName(state: *runtime.AppState) void {
    const sheet = &state.companion_controller.sheet;
    const candidate = name_suggestions.nextForRoster(&state.companion_roster);
    name_field.setText(state.allocator, candidate) catch return;
    name_field.selectAll();
    sheet.error_text.set("");
}

/// Current choice of a grouped control, for arrow keys.
fn sheetGroupValue(state: *runtime.AppState, action: controller.HitAction) ?struct { value: usize, count: usize, columns: usize } {
    const companion = &state.companion_controller;
    const sheet = &companion.sheet;
    return switch (action) {
        .sheet_home => blk: {
            var homes: [companion_roster.MAX_REMOTE_HOSTS + 2]companion_roster.CreateHome = undefined;
            const count = state.companionCreateHomeChoices(&homes);
            const resolved = state.resolveCompanionCreateHome();
            var value: usize = 0;
            for (homes[0..count], 0..) |*h, idx| {
                if (h.host_id.eql(resolved.host_id.slice())) {
                    value = idx;
                    break;
                }
            }
            break :blk .{ .value = value, .count = count, .columns = 0 };
        },
        .sheet_look => .{ .value = @backingInt(sheet.appearance.look), .count = companion_roster.Look.all.len, .columns = LOOK_COLUMNS },
        .sheet_shape => .{ .value = @backingInt(sheet.appearance.shape), .count = companion_roster.Shape.all.len, .columns = SHAPE_COLUMNS },
        .sheet_color => .{ .value = colorChoiceIndex(sheet.appearance.color) orelse 0, .count = COLOR_CHOICES, .columns = COLOR_COLUMNS },
        .sheet_scope => .{ .value = if (state.companion_roster.activeConst()) |active| @backingInt(active.scope) else 0, .count = 2, .columns = 1 },
        .sheet_brain => blk: {
            const home = state.resolveCompanionCreateHome();
            const count = if (home.is_remote) state.remote_companion_sync.create_catalog.provider_count else companion.brain_provider_count;
            break :blk .{ .value = sheet.brain, .count = count, .columns = 0 };
        },
        .sheet_model => blk: {
            const home = state.resolveCompanionCreateHome();
            if (home.is_remote) {
                const cat = &state.remote_companion_sync.create_catalog;
                if (cat.provider_count == 0) break :blk .{ .value = 0, .count = 0, .columns = 0 };
                const count = cat.modelCountForProvider(cat.providers[@min(sheet.brain, cat.provider_count - 1)].id.slice());
                break :blk .{ .value = sheet.model, .count = count, .columns = 0 };
            }
            break :blk .{ .value = sheet.model, .count = @min(state.companionSheetModelOptions().len, MAX_SHEET_MODELS), .columns = 0 };
        },
        .sheet_autonomy => .{ .value = @backingInt(sheet.autonomy), .count = companion_roster.Autonomy.all.len, .columns = 0 },
        .sheet_effort => blk: {
            var levels: [runtime.AppState.MAX_COMPANION_REASONING_LEVELS]runtime.AppState.CompanionReasoningLevel = undefined;
            break :blk .{ .value = sheet.effort, .count = state.companionSheetEffortLevels(&levels), .columns = 0 };
        },
        .sheet_speed => .{ .value = @intFromBool(sheet.fast), .count = 2, .columns = 0 },
        .sheet_tab => .{ .value = @backingInt(sheet.tab), .count = std.enums.values(controller.SheetTab).len, .columns = 0 },
        else => null,
    };
}

/// Arrow keys inside a grouped control move its choice (and apply it).
fn moveSheetGroup(state: *runtime.AppState, action: controller.HitAction, key: palette.event.Keycode) bool {
    const group = sheetGroupValue(state, action) orelse return false;
    if (group.count == 0) return false;
    const last = group.count - 1;
    const vertical_step = if (group.columns > 0) group.columns else 1;
    var next: usize = switch (key) {
        .left => group.value -| 1,
        .right => @min(group.value + 1, last),
        .up => group.value -| vertical_step,
        .down => @min(group.value + vertical_step, last),
        .home => 0,
        .end => last,
        else => return false,
    };
    if (action == .sheet_tab) {
        // Skip the Shape tab when the look is not Cubby.
        const look = state.companion_controller.sheet.appearance.look;
        while (!sheetTabVisible(@fromBackingInt(@intCast(next)), look)) {
            next = if (next > group.value) @min(next + 1, last) else next -| 1;
            if (next == 0 or next == last) break;
        }
    }
    if (next != group.value) activateSheetControl(state, action, next);
    return true;
}

fn scrollSheetFocusIntoView(state: *runtime.AppState) void {
    const companion = &state.companion_controller;
    const focus = companion.sheet.focus orelse return;
    if (!focus.scrolls or !companion.menu.isSheet()) return;
    const frame = sheetFrame(computeGeometry(state, companion.frame_width, companion.frame_height));
    const margin = 8.0 * companionScale();
    const content_y = focus.rect.y - frame.viewport.y + companion.sheet.scroll_y - margin;
    companion.sheet.scrollIntoView(.{ .x = focus.rect.x, .y = content_y, .w = focus.rect.w, .h = focus.rect.h + margin * 2.0 }, frame.viewport.h);
}

/// Re-registers hits and stops after a key changed the layout; the next
/// frame's `refreshHits` resyncs state.
fn refreshSheetHits(state: *runtime.AppState) void {
    const companion = &state.companion_controller;
    registerHits(state, computeGeometry(state, companion.frame_width, companion.frame_height));
    state.markDirty();
}

/// Keys for an open companion menu or sheet: Tab/Shift+Tab move focus,
/// arrows move within a group (or between menu rows), Enter/Space activate,
/// and the focused name field edits text. Escape is handled by the caller.
pub fn handleSheetKeyDown(state: *runtime.AppState, event: *const palette.event.KeyEvent) bool {
    if (!state.isCompanionEnabled() or !event.down) return false;
    const companion = &state.companion_controller;
    const in_menu = companion.menu == .companions or companion.menu == .scope or companion.menu == .more or companion.menu == .live_settings;
    if (!companion.menu.isSheet() and !in_menu) return false;
    // A sheet only takes keys while it has keyboard focus (a click elsewhere
    // hands the keyboard back to the app).
    if (companion.menu.isSheet() and !ownsKeyboard(state)) return false;
    const sheet = &companion.sheet;
    const chord = event.mod.primary() or event.mod.alt;
    if (event.key == .tab and !chord) {
        _ = sheet.moveFocus(!event.mod.shift);
        scrollSheetFocusIntoView(state);
        scrollLiveVoiceFocusIntoView(state);
        refreshSheetHits(state);
        return true;
    }
    if (in_menu and !chord and (event.key == .down or event.key == .up)) {
        _ = sheet.moveFocus(event.key == .down);
        scrollLiveVoiceFocusIntoView(state);
        refreshSheetHits(state);
        return true;
    }
    const focus = sheet.focus orelse return false;
    if (focus.action == .sheet_name_field) {
        // Shift+Insert pastes on Linux without a primary modifier.
        if (event.key == .insert and event.mod.shift and !chord) {
            if (state.readClipboardTextForPaste()) |pasted| {
                defer state.allocator.free(pasted);
                if (name_field.insert(state.allocator, pasted) catch false) sheet.error_text.set("");
            }
            refreshSheetHits(state);
            return true;
        }
        // Chords are keybinds (the companion toggle included) unless they are
        // the field's own editing shortcuts.
        if (chord and !nameFieldChord(event)) return false;
        const result = name_field.handleKeyWithClipboard(state, event.key, event.mod) catch return true;
        switch (result) {
            .submit => activateSheetControl(state, .sheet_submit, 0),
            .moved, .changed => sheet.error_text.set(""),
            .cancel => {},
            // Plain keys are typing (their text arrives separately).
            .unhandled => if (chord) return false,
        }
        refreshSheetHits(state);
        return true;
    }
    if (chord) return false;
    switch (event.key) {
        .@"return", .kp_enter, .space => {
            sheet.focus_visible = true;
            if (in_menu and (focus.action == .sheet_scope or focus.action == .sheet_scope_workspace)) {
                activateSheetControl(state, focus.action, focus.index);
            } else if (in_menu) {
                runMenuAction(state, focus.action, focus.index);
            } else if (sheetGroupValue(state, focus.action) == null) {
                activateSheetControl(state, focus.action, focus.index);
            }
        },
        .left, .right, .up, .down, .home, .end => {
            sheet.focus_visible = true;
            _ = moveSheetGroup(state, focus.action, event.key);
        },
        else => return false,
    }
    refreshSheetHits(state);
    return true;
}

/// Ctrl/Cmd chords the name field handles itself.
fn nameFieldChord(event: *const palette.event.KeyEvent) bool {
    if (event.mod.alt or !event.mod.primary()) return false;
    return switch (event.key) {
        .a, .c, .x, .v, .left, .right, .backspace, .delete, .home, .end => true,
        else => false,
    };
}

/// True while the companion owns the keyboard: a sheet control (or the name
/// field) has focus, or the companion composer does.
pub fn ownsKeyboard(state: *const runtime.AppState) bool {
    if (!state.isCompanionEnabled()) return false;
    const companion = &state.companion_controller;
    if (companion.menu.isSheet() and companion.sheet.focus != null) return true;
    return state.companion_composer.focused;
}

/// Typing goes to the focused name field only; otherwise text reaches the app.
pub fn handleSheetTextInput(state: *runtime.AppState, text: []const u8) bool {
    if (!state.isCompanionEnabled()) return false;
    const companion = &state.companion_controller;
    if (!companion.menu.isSheet() or !companion.sheet.focusIs(.sheet_name_field, 0)) return false;
    if (name_field.insert(state.allocator, text) catch false) companion.sheet.error_text.set("");
    state.markDirty();
    return true;
}

/// Companion menu actions, shared by clicks and Enter/Space.
fn runMenuAction(state: *runtime.AppState, action: controller.HitAction, index: usize) void {
    switch (action) {
        .menu_select_companion => {
            // The main view's chat follows the header; left behind, a message
            // meant for one companion would go to the other.
            const main_view = state.companionMainViewActive();
            state.selectCompanion(index);
            if (main_view) openFullView(state, state.companion_roster.active_index, null);
        },
        .menu_new_companion => openCreateSheet(state),
        .menu_new_conversation => state.startNewCompanionConversation(),
        .menu_edit => openEditSheet(state),
        .menu_rename => state.beginCompanionRename(),
        .menu_orders => state.beginCompanionOrders(),
        .menu_remove => state.removeActiveCompanion(),
        .menu_lead => state.makeActiveCompanionLead(),
        // "⋯" → "Works across: …" / "Brain: …" open their popovers.
        .full_scope => {
            state.prepareCompanionScopeMenu();
            state.companion_controller.openMenu(.scope);
        },
        .brain_menu => state.companion_controller.openMenu(.brain),
        .live_provider => state.live_voice.chooseProvider(state, index),
        .live_voice => state.live_voice.chooseVoice(state, index),
        else => {},
    }
}

/// Opens the create sheet on its own when the daemon roster is empty (fresh
/// install or the v2 reset), and drops an Edit sheet whose companion left.
fn reconcileSheets(state: *runtime.AppState) void {
    const companion = &state.companion_controller;
    const roster = &state.companion_roster;
    if (companion.menu == .edit and roster.activeConst() == null) companion.closeMenu();
    // Once per panel open, so Cancel and Escape stick (`collapse` re-arms it).
    if (companion.visibility == .sidecar_open and !companion.create_auto_opened and roster.loaded and roster.count == 0 and
        companion.menu != .create and !state.companion_sync.busy() and !state.companion_sync.hasPendingMutations())
    {
        companion.create_auto_opened = true;
        openCreateSheet(state);
    }
}

/// Tests own the allocator the field grew with.
fn resetNameField(allocator: std.mem.Allocator) void {
    name_field.deinit(allocator);
    name_dragging = false;
    name_scroll_x = 0.0;
    name_suggestions = .{};
}

const BrainMenuLayout = struct {
    menu: palette.Rect,
    providers: [controller.MAX_BRAIN_PROVIDERS]palette.Rect,
    provider_count: usize,
    list: palette.Rect,
    /// "Reasoning" caption and level chips; empty when the companion's
    /// current model has no levels or another provider tab is browsed.
    reasoning_title: palette.Rect,
    reasoning: [runtime.AppState.MAX_COMPANION_REASONING_LEVELS]palette.Rect,
    reasoning_count: usize,
    /// R3 "SPEED" caption and Standard / Fast chips (empty when not offered).
    speed_title: palette.Rect = .{},
    speed: [2]palette.Rect = .{ .{}, .{} },
};

fn brainMenuLayout(state: *runtime.AppState, geometry: Geometry) BrainMenuLayout {
    const s = companionScale();
    const companion = &state.companion_controller;
    var layout: BrainMenuLayout = undefined;
    const x = geometry.panel.x + 12.0 * s;
    const menu_w = geometry.panel.w - 24.0 * s;
    const menu_top = geometry.header.y + geometry.header.h - 4.0 * s;
    var chip_x = x + 10.0 * s;
    var chip_y = menu_top + 46.0 * s;
    layout.provider_count = companion.brain_provider_count;
    for (companion.brain_providers[0..companion.brain_provider_count], 0..) |*provider, index| {
        const chip_w = text_measure.textWidth(.ui_bold, 11.0 * s, provider.label.slice()) + 22.0 * s;
        if (chip_x + chip_w > x + menu_w - 10.0 * s and chip_x > x + 10.0 * s) {
            chip_x = x + 10.0 * s;
            chip_y += 30.0 * s;
        }
        layout.providers[index] = .{ .x = chip_x, .y = chip_y, .w = chip_w, .h = 24.0 * s };
        chip_x += chip_w + 6.0 * s;
    }
    const list_top = chip_y + 34.0 * s;

    // Reasoning chips sit under the model list, for the model in use.
    var levels: [runtime.AppState.MAX_COMPANION_REASONING_LEVELS]runtime.AppState.CompanionReasoningLevel = undefined;
    layout.reasoning_count = if (state.companionBrowsingCurrentProvider()) state.companionReasoningLevels(&levels) else 0;
    var reasoning_h: f32 = 0.0;
    if (layout.reasoning_count > 0) {
        var rx = x + 10.0 * s;
        var rows: f32 = 1.0;
        for (levels[0..layout.reasoning_count], 0..) |level, index| {
            const w = text_measure.textWidth(.ui_bold, 11.0 * s, level.label) + 20.0 * s;
            if (rx + w > x + menu_w - 10.0 * s and rx > x + 10.0 * s) {
                rx = x + 10.0 * s;
                rows += 1.0;
            }
            // y is relative here; shifted below once the list height is known.
            layout.reasoning[index] = .{ .x = rx, .y = (rows - 1.0) * 30.0 * s, .w = w, .h = 24.0 * s };
            rx += w + 6.0 * s;
        }
        reasoning_h = 10.0 * s + 20.0 * s + rows * 30.0 * s;
    }

    const speed_shown = state.companionBrowsingCurrentProvider() and state.companionFastSupported();
    const speed_h: f32 = if (speed_shown) 10.0 * s + 20.0 * s + 30.0 * s else 0.0;
    const available = @max(geometry.footer.y - list_top - 16.0 * s - reasoning_h - speed_h, 60.0 * s);
    const options = state.companionBrainModelOptions();
    const list_h = @min(@as(f32, @floatFromInt(@max(options.len, 1))) * BRAIN_ROW_HEIGHT * s, available);
    layout.list = .{ .x = x + 6.0 * s, .y = list_top, .w = menu_w - 12.0 * s, .h = list_h };
    const reasoning_top = list_top + list_h + 10.0 * s;
    layout.reasoning_title = if (layout.reasoning_count > 0) .{ .x = x + 14.0 * s, .y = reasoning_top, .w = menu_w - 28.0 * s, .h = 16.0 * s } else .{ .x = x, .y = reasoning_top };
    for (layout.reasoning[0..layout.reasoning_count]) |*chip| chip.y += reasoning_top + 20.0 * s;
    layout.speed_title = .{};
    layout.speed = .{ .{}, .{} };
    if (speed_shown) {
        // Below the reasoning block (which ends `reasoning_h - 10` under its top).
        const speed_top = reasoning_top + reasoning_h;
        layout.speed_title = .{ .x = x + 14.0 * s, .y = speed_top, .w = menu_w - 28.0 * s, .h = 16.0 * s };
        var sx = x + 10.0 * s;
        for (&layout.speed, [_][]const u8{ "Standard", "Fast" }) |*chip, label| {
            const w = text_measure.textWidth(.ui_bold, 11.0 * s, label) + 20.0 * s;
            chip.* = .{ .x = sx, .y = speed_top + 20.0 * s, .w = w, .h = 24.0 * s };
            sx += w + 6.0 * s;
        }
    }
    layout.menu = .{ .x = x, .y = menu_top, .w = menu_w, .h = list_top + list_h + reasoning_h + speed_h + 8.0 * s - menu_top };
    companion.brain_max_scroll = @max(@as(f32, @floatFromInt(options.len)) * BRAIN_ROW_HEIGHT * s - list_h, 0.0);
    companion.brain_scroll_y = std.math.clamp(companion.brain_scroll_y, 0.0, companion.brain_max_scroll);
    return layout;
}

fn brainRowRect(layout: BrainMenuLayout, index: usize, scroll_y: f32) palette.Rect {
    const s = companionScale();
    return .{ .x = layout.list.x, .y = layout.list.y + @as(f32, @floatFromInt(index)) * BRAIN_ROW_HEIGHT * s - scroll_y, .w = layout.list.w, .h = BRAIN_ROW_HEIGHT * s };
}

fn registerBrainMenuHits(state: *runtime.AppState, geometry: Geometry) void {
    const companion = &state.companion_controller;
    const layout = brainMenuLayout(state, geometry);
    companion.addHit(geometry.window, .menu_dismiss);
    companion.addHit(layout.menu, .body);
    for (layout.providers[0..layout.provider_count], 0..) |rect, index| companion.addIndexedHit(rect, .brain_provider, index);
    const options = state.companionBrainModelOptions();
    for (0..options.len) |index| {
        const row = brainRowRect(layout, index, companion.brain_scroll_y);
        const visible = intersectRects(row, layout.list) orelse continue;
        companion.addIndexedHit(visible, .brain_model, index);
    }
    for (layout.reasoning[0..layout.reasoning_count], 0..) |rect, index| companion.addIndexedHit(rect, .brain_reasoning, index);
    for (layout.speed, 0..) |rect, index| if (rect.w > 0.0) companion.addIndexedHit(rect, .brain_speed, index);
}

// Brain picker: any connected provider and model can drive the companion.
fn renderBrainMenu(state: *runtime.AppState, geometry: Geometry) void {
    const s = companionScale();
    const chrome = theme.companionChrome();
    const companion = &state.companion_controller;
    const layout = brainMenuLayout(state, geometry);
    renderMenuSurface(state, layout.menu);
    const title = framePrint(state, "{s}'s brain", .{companion.identity.name.slice()});
    queueBoldText(state, .{ .x = layout.menu.x + 14.0 * s, .y = layout.menu.y + 10.0 * s, .w = layout.menu.w - 28.0 * s, .h = 17.0 * s }, title, color(chrome.text), 12.5 * s, layout.menu);
    queueText(state, .{ .x = layout.menu.x + 14.0 * s, .y = layout.menu.y + 27.0 * s, .w = layout.menu.w - 28.0 * s, .h = 15.0 * s }, "Any connected model works. Switching provider keeps the conversation.", color(chrome.text_subtle), 10.5 * s, layout.menu);
    if (layout.provider_count == 0) {
        queueText(state, .{ .x = layout.menu.x + 14.0 * s, .y = layout.menu.y + 50.0 * s, .w = layout.menu.w - 28.0 * s, .h = 16.0 * s }, "No providers are connected yet. Sign in from Settings → Providers.", color(chrome.text_muted), 11.0 * s, layout.menu);
        return;
    }
    for (layout.providers[0..layout.provider_count], 0..) |rect, index| {
        const provider = &companion.brain_providers[index];
        const browsing = index == companion.brain_provider_index;
        queuePanel(state, rect, color(if (browsing) opaqueOver(chrome.surface_deep, chrome.menu_selected) else chrome.surface_deep), color(if (browsing) chrome.accent else hairline()), 12.0 * s, 1.0 * s);
        queueCenteredText(state, rect, provider.label.slice(), color(if (browsing) chrome.text else chrome.text_muted), 11.0 * s, .ui_bold, rect);
        if (provider.selected) queueRoundedRect(state, .{ .x = rect.x + rect.w - 7.0 * s, .y = rect.y + 2.0 * s, .w = 5.0 * s, .h = 5.0 * s }, color(chrome.accent), 2.5 * s);
    }
    const options = state.companionBrainModelOptions();
    for (options, 0..) |option, index| {
        const row = brainRowRect(layout, index, companion.brain_scroll_y);
        if (row.y + row.h < layout.list.y or row.y > layout.list.y + layout.list.h) continue;
        const selected = state.companionBrainModelSelected(index);
        if (selected) queueRoundedRectClipped(state, row, color(opaqueOver(chrome.surface_deep, chrome.menu_selected)), 7.0 * s, layout.list);
        const text_w = @max(row.w - 40.0 * s, 0.0);
        queueText(state, .{ .x = row.x + 10.0 * s, .y = row.y + (row.h - 17.0 * s) * 0.5, .w = text_w, .h = 17.0 * s }, truncatedText(state, .ui, 12.0 * s, text_w, option.label), color(chrome.text), 12.0 * s, layout.list);
        if (selected) queueText(state, .{ .x = row.x + row.w - 24.0 * s, .y = row.y + (row.h - 17.0 * s) * 0.5, .w = 14.0 * s, .h = 17.0 * s }, "✓", color(chrome.accent), 12.0 * s, layout.list);
    }
    if (layout.reasoning_count > 0) {
        queueBoldText(state, layout.reasoning_title, "REASONING", color(chrome.text_subtle), 10.0 * s, layout.menu);
        var levels: [runtime.AppState.MAX_COMPANION_REASONING_LEVELS]runtime.AppState.CompanionReasoningLevel = undefined;
        const count = @min(state.companionReasoningLevels(&levels), layout.reasoning_count);
        const selected_index = state.companionReasoningSelectedIndex();
        for (levels[0..count], layout.reasoning[0..count], 0..) |level, chip, index| {
            const selected = selected_index != null and selected_index.? == index;
            const fill = if (selected) chrome.accent else chrome.surface_deep;
            queuePanel(state, chip, color(fill), color(if (selected) chrome.accent else chrome.border), chip.h * 0.5, 1.0 * s);
            const label_w = text_measure.textWidth(.ui_bold, 11.0 * s, level.label);
            queueBoldText(state, .{ .x = chip.x + (chip.w - label_w) * 0.5, .y = chip.y + (chip.h - 15.0 * s) * 0.5, .w = label_w + 1.0, .h = 15.0 * s }, level.label, color(if (selected) surface() else chrome.text), 11.0 * s, layout.menu);
        }
    }
    if (layout.speed[0].w > 0.0) {
        queueBoldText(state, layout.speed_title, "SPEED", color(chrome.text_subtle), 10.0 * s, layout.menu);
        const fast = state.companionFastOn();
        for (layout.speed, [_][]const u8{ "Standard", "Fast" }, 0..) |chip, label, index| {
            const selected = (index == 1) == fast;
            queuePanel(state, chip, color(if (selected) chrome.accent else chrome.surface_deep), color(if (selected) chrome.accent else chrome.border), chip.h * 0.5, 1.0 * s);
            const label_w = text_measure.textWidth(.ui_bold, 11.0 * s, label);
            queueBoldText(state, .{ .x = chip.x + (chip.w - label_w) * 0.5, .y = chip.y + (chip.h - 15.0 * s) * 0.5, .w = label_w + 1.0, .h = 15.0 * s }, label, color(if (selected) surface() else chrome.text), 11.0 * s, layout.menu);
        }
    }
}

// ---- shared character helpers ------------------------------------------------

fn rectInside(inner: palette.Rect, outer: palette.Rect) bool {
    return inner.w > 0.0 and inner.h > 0.0 and inner.x >= outer.x and inner.y >= outer.y and
        inner.x + inner.w <= outer.x + outer.w + 0.5 and inner.y + inner.h <= outer.y + outer.h + 0.5;
}

fn framePrint(state: *runtime.AppState, comptime format: []const u8, args: anytype) []const u8 {
    return std.fmt.allocPrint(state.palette_frame_text_arena.allocator(), format, args) catch "";
}

fn activeAppearance(state: *const runtime.AppState) companion_roster.Appearance {
    return state.companion_controller.identity.appearance;
}

// ---- avatar adapter ----------------------------------------------------------
//
// Every avatar in the Companion UI (dock, header, empty state, call pill,
// companion menu, create and edit sheets) is drawn through `drawAvatar` and
// sized through `avatarSize`; the art itself (9 looks, Cubby shapes, color
// modes, per-look motion) is `ui/companion_art.zig`.

const AvatarSize = struct { w: f32, h: f32 };

/// Art aspect of a look: its view box.
fn avatarSize(look: companion_roster.Look) AvatarSize {
    const box = companion_art_data.view_boxes[@backingInt(look)];
    return .{ .w = box[2], .h = box[3] };
}

/// Fits a look into a slot, preserving its art aspect and bottom-centering it.
fn avatarInSlot(slot: palette.Rect, look: companion_roster.Look) palette.Rect {
    const size = avatarSize(look);
    const scale = @min(slot.w / size.w, slot.h / size.h);
    if (scale <= 0.0) return .{ .x = slot.x, .y = slot.y };
    const w = size.w * scale;
    const h = size.h * scale;
    return .{ .x = slot.x + (slot.w - w) * 0.5, .y = slot.y + (slot.h - h), .w = w, .h = h };
}

/// Monotonic clock shared by every avatar in a frame and the frame pacer.
fn avatarClockMs() i64 {
    return @intCast(@divTrunc(profiler.nowNs(), std.time.ns_per_ms));
}

/// True while an animated avatar is on screen (main loop's ~30fps tier).
pub fn avatarAnimating() bool {
    return companion_art.animationActive(avatarClockMs());
}

fn avatarState(visual: controller.VisualState) companion_art.State {
    return switch (visual.pose) {
        .idle => .idle,
        .working => .working,
        .approval => .waiting,
        .paused => .blocked,
    };
}

fn artColor(color_mode: companion_roster.Color) companion_art.ColorChoice {
    return switch (color_mode) {
        .auto => .auto,
        .original => .original,
        .hex => |rgb| .{ .custom = rgb },
    };
}

const AvatarOptions = struct {
    /// Picker thumbnails stay still and badge-free.
    thumbnail: bool = false,
    /// The art's own status badge (off for small rail avatars).
    badge: bool = true,
    clip: ?palette.Rect = null,
};

fn drawAvatar(state: *runtime.AppState, rect: palette.Rect, visual: controller.VisualState, appearance: companion_roster.Appearance) void {
    drawAvatarWith(state, rect, visual, appearance, .{});
}

fn drawAvatarWith(state: *runtime.AppState, rect: palette.Rect, visual: controller.VisualState, appearance: companion_roster.Appearance, options: AvatarOptions) void {
    if (rect.w <= 0.0 or rect.h <= 0.0) return;
    // Unit tests run without a renderer to upload avatar textures to.
    if (!builtin.is_test) {
        const avatar: companion_art.Avatar = .{
            .look = @fromBackingInt(@intCast(@backingInt(appearance.look))),
            .shape = @fromBackingInt(@intCast(@backingInt(appearance.shape))),
            .color = artColor(appearance.color),
            .state = if (options.thumbnail) .idle else avatarState(visual),
            // "Match companion colors to theme" off renders Auto as Original.
            .match_theme_colors = state.app_config.companion_match_theme_colors,
        };
        // "Reduce companion motion" (Settings) gives static poses.
        const reduce_motion = options.thumbnail or state.app_config.reduced_motion.companion;
        companion_art.drawAvatarOptions(state, rect, avatar, companion_art.ThemeColors.fromActive(), avatarClockMs(), reduce_motion, .{ .clip = options.clip, .status_badge = options.badge and !options.thumbnail });
    }
    if (visual.live != .none) renderLiveCue(state, rect, visual);
}

// Live voice badge on the character's lower right: a mic ring while it
// listens, three level bars while it speaks.
fn renderLiveCue(state: *runtime.AppState, rect: palette.Rect, visual: controller.VisualState) void {
    const s = companionScale();
    const chrome = theme.companionChrome();
    const size = @max(@min(rect.w, rect.h) * 0.42, 12.0 * s);
    const badge: palette.Rect = .{ .x = rect.x + rect.w - size * 0.8, .y = rect.y + rect.h - size * 0.85, .w = size, .h = size };
    const fill = if (visual.live == .speaking) chrome.accent else surface();
    queuePanel(state, badge, color(fill), color(chrome.accent), size * 0.5, 1.0 * s);
    if (visual.live == .listening) {
        const icon = size * 0.62;
        queueWaveform(state, .{ .x = badge.x + (badge.w - icon) * 0.5, .y = badge.y + (badge.h - icon) * 0.5, .w = icon, .h = icon }, color(chrome.accent), badge);
        return;
    }
    const bar_w = @max(@round(size * 0.13), 1.0);
    const gap = @max(@round(size * 0.08), 1.0);
    const span = bar_w * 3.0 + gap * 2.0;
    const level = std.math.clamp(visual.live_level, 0.0, 1.0);
    const weights = [_]f32{ 0.6, 1.0, 0.75 };
    for (weights, 0..) |weight, index| {
        const h = size * (0.22 + 0.42 * level * weight);
        const x = badge.x + (badge.w - span) * 0.5 + @as(f32, @floatFromInt(index)) * (bar_w + gap);
        queueRoundedRect(state, .{ .x = @round(x), .y = badge.y + (badge.h - h) * 0.5, .w = bar_w, .h = h }, color(chrome.accent_fg), bar_w * 0.5);
    }
}

fn liveSpeaking(state: *runtime.AppState) bool {
    const live = state.live_voice.presentation();
    return live.phase == .live and live.activity == .speaking;
}

/// The character's pose plus the Live voice cue.
fn characterVisual(state: *runtime.AppState) controller.VisualState {
    var visual = state.companion_controller.visualState();
    const live = state.live_voice.presentation();
    if (live.phase == .live) {
        visual.live = if (live.activity == .speaking) .speaking else .listening;
        visual.live_level = if (live.activity == .speaking) live.output_level else live.input_level;
    }
    return visual;
}

// Header Live button: the phone apps' waveform, on an accent fill while
// Live runs (like iOS `waveform.circle.fill`).
fn renderLiveButton(state: *runtime.AppState, rect: palette.Rect) void {
    if (rect.w <= 0.0 or rect.h <= 0.0) return;
    const s = companionScale();
    const chrome = theme.companionChrome();
    const on = state.live_voice.engine != null;
    if (on) {
        queuePanel(state, rect, color(chrome.accent), color(chrome.accent), 7.0 * s, 1.0 * s);
    } else {
        queuePanel(state, rect, color(headerButtonFill(headerButtonHovered(state, rect))), color(hairline()), 7.0 * s, 1.0 * s);
    }
    const icon = 15.0 * s;
    queueWaveform(state, .{ .x = rect.x + (rect.w - icon) * 0.5, .y = rect.y + (rect.h - icon) * 0.5, .w = icon, .h = icon }, color(if (on) chrome.accent_fg else headerGlyphColor(headerButtonHovered(state, rect))), rect);
}

/// The mobile Live glyph (`ic_waveform`): five rounded bars on a 24-unit
/// grid at x = 3, 7, 11, 15, 19, two units wide, 4/12/18/10/4 tall, centred.
/// Drawn as shapes with whole-pixel bar widths so it stays crisp at any scale.
/// Clipped like the text beside it, so a label scrolled out of the
/// conversation never paints over the header.
fn queueWaveform(state: *runtime.AppState, rect: palette.Rect, fill: palette.Color, clip: palette.Rect) void {
    if (rect.w <= 0.0 or rect.h <= 0.0) return;
    const unit = @min(rect.w, rect.h) / 24.0;
    const origin_x = rect.x + (rect.w - 24.0 * unit) * 0.5;
    const mid_y = rect.y + rect.h * 0.5;
    const bar_w = @max(@round(2.0 * unit), 1.0);
    const heights = [_]f32{ 4.0, 12.0, 18.0, 10.0, 4.0 };
    for (heights, 0..) |height, index| {
        const x = @round(origin_x + (3.0 + 4.0 * @as(f32, @floatFromInt(index))) * unit);
        const h = @max(height * unit, bar_w);
        queueRoundedRectClipped(state, .{ .x = x, .y = mid_y - h * 0.5, .w = bar_w, .h = h }, fill, bar_w * 0.5, clip);
    }
}

/// Speaker of a saved Live voice line ("You", "Moss"), or null for typed turns.
/// The small label above a voice line ("Moss · voice", with a waveform) or
/// a mid-turn steer ("You · steering").
const RowLabel = struct { speaker: []const u8, steer: bool = false, exchange: bool = false };

/// Speaker of a saved Live voice line or a steer, or null for typed turns.
fn voiceSpeaker(item: *const controller.ActivityItem) ?RowLabel {
    if (item.kind != .user and item.kind != .assistant) return null;
    // Rows of an opened exchange each say who wrote them.
    if (item.exchange != 0) return .{ .speaker = item.author.slice(), .exchange = true };
    if (item.kind == .user and std.mem.eql(u8, item.author.slice(), runtime.AppState.COMPANION_STEER_AUTHOR)) return .{ .speaker = "You", .steer = true };
    return .{ .speaker = live_voice.voiceSpeaker(item.author.slice()) orelse return null };
}

fn voiceLabelText(state: *runtime.AppState, label: RowLabel) []const u8 {
    if (label.exchange) return truncatedText(state, .ui, VOICE_LABEL_FONT * companionScale(), theme.scaledUi(READING_MAX_CSS) * 0.5, label.speaker);
    return framePrint(state, "{s} · {s}", .{ label.speaker, if (label.steer) "steering" else "voice" });
}

/// A "Live" system note (session header, hand-offs) gets the waveform too.
fn isLiveNote(item: *const controller.ActivityItem) bool {
    return item.kind == .system and std.mem.eql(u8, item.author.slice(), "Live");
}

/// Small waveform plus "<speaker> · voice", as on the phones.
fn renderVoiceLabel(state: *runtime.AppState, x: f32, y: f32, row_label: RowLabel, user: bool, clip: palette.Rect) void {
    const s = companionScale();
    const chrome = theme.companionChrome();
    const icon: f32 = if (row_label.steer or row_label.exchange) 0.0 else 11.0 * s;
    const font = VOICE_LABEL_FONT * s;
    const label = voiceLabelText(state, row_label);
    const label_w = text_measure.textWidth(.ui, font, label);
    if (!row_label.steer and !row_label.exchange) queueWaveform(state, .{ .x = x, .y = y + (VOICE_LABEL_H * s - icon) * 0.5, .w = icon, .h = icon }, color(if (user) chrome.text_muted else chrome.accent), clip);
    const text_x = x + if (row_label.steer or row_label.exchange) 0.0 else icon + 4.0 * s;
    queueText(state, .{ .x = text_x, .y = y + (VOICE_LABEL_H * s - font * 1.3) * 0.5, .w = label_w + 1.0, .h = font * 1.3 }, label, color(if (user) chrome.text_muted else chrome.text_subtle), font, clip);
}

fn voiceLabelWidth(state: *runtime.AppState, row_label: RowLabel) f32 {
    const s = companionScale();
    const icon: f32 = if (row_label.steer or row_label.exchange) 0.0 else 11.0 * s + 4.0 * s;
    return icon + text_measure.textWidth(.ui, VOICE_LABEL_FONT * s, voiceLabelText(state, row_label));
}

// ---- Live voice call pill -------------------------------------------------------

const NF_MD_COG = "\u{F0493}";
const NF_MD_MICROPHONE = "\u{F036C}";
const NF_MD_MICROPHONE_OFF = "\u{F036D}";
const NF_MD_CLOSED_CAPTION = "\u{F016E}";
const NF_MD_CLOSE = "\u{F0156}";

/// The floating call bar while Live voice runs (Grok-style): the character,
/// a dotted level meter, then settings, captions, mute and a red end button.
/// A captions card hangs under it; a failed call shows its reason instead.
const LivePillLayout = struct {
    pill: palette.Rect,
    avatar: palette.Rect,
    meter: palette.Rect,
    settings: palette.Rect,
    captions: palette.Rect,
    mute: palette.Rect,
    end: palette.Rect,
    /// Zero-sized when captions are hidden or the call failed.
    card: palette.Rect,
};

fn livePillLayout(state: *runtime.AppState, geometry: Geometry) ?LivePillLayout {
    const docked = state.companion_controller.visibility != .sidecar_open;
    // Open: over the conversation's top. Collapsed (Live started from the
    // keybind): just above the Companion bubble, its card stacked above it.
    const area = if (docked) geometry.window else geometry.panel;
    if (area.w < 200.0 * companionScale()) return null;
    const live = state.live_voice.presentation();
    const failed = !live.active() and live.error_message != null;
    if (!live.active() and !failed) return null;
    const s = companionScale();
    const h = LIVE_PILL_H * s;
    const pad = 7.0 * s;
    const button = LIVE_PILL_BUTTON * s;
    const gap = 8.0 * s;
    const avatar = button;
    const controls: f32 = if (failed) 1.0 else 4.0;
    const fixed = pad * 2.0 + avatar + 12.0 * s * 2.0 + controls * button + (controls - 1.0) * gap;
    const max_w = area.w - 24.0 * s;
    const meter_w = std.math.clamp(max_w - fixed, 40.0 * s, (if (failed) LIVE_PILL_ERROR_W else LIVE_PILL_METER_W) * s);
    const w = @min(fixed + meter_w, max_w);
    const pill_x = if (docked)
        std.math.clamp(geometry.dock_bubble.x + geometry.dock_bubble.w - w, area.x + 12.0 * s, @max(area.x + area.w - 12.0 * s - w, area.x))
    else
        geometry.panel.x + (geometry.panel.w - w) * 0.5;
    const pill_y = if (docked) @max(geometry.dock.y - 10.0 * s - h, area.y + 8.0 * s) else geometry.header.y + geometry.header.h + 10.0 * s;
    const pill: palette.Rect = .{ .x = @round(pill_x), .y = @round(pill_y), .w = @round(w), .h = @round(h) };
    const cy = pill.y + (pill.h - button) * 0.5;
    const avatar_rect: palette.Rect = .{ .x = pill.x + pad, .y = cy, .w = avatar, .h = avatar };
    const end: palette.Rect = .{ .x = pill.x + pill.w - pad - button, .y = cy, .w = button, .h = button };
    const mute: palette.Rect = if (failed) .{ .x = end.x, .y = cy } else .{ .x = end.x - gap - button, .y = cy, .w = button, .h = button };
    const captions: palette.Rect = if (failed) .{ .x = end.x, .y = cy } else .{ .x = mute.x - gap - button, .y = cy, .w = button, .h = button };
    const settings: palette.Rect = if (failed) .{ .x = end.x, .y = cy } else .{ .x = captions.x - gap - button, .y = cy, .w = button, .h = button };
    const meter_right = (if (failed) end.x else settings.x) - 12.0 * s;
    const meter_x = avatar_rect.x + avatar_rect.w + 12.0 * s;
    const meter: palette.Rect = .{ .x = meter_x, .y = pill.y, .w = @max(meter_right - meter_x, 0.0), .h = pill.h };
    const show_card = !failed and state.companion_controller.live_captions_shown;
    const card_h = (LIVE_CAPTION_FONT * 1.4 * 2.0 + 16.0) * s;
    const card_y = if (docked) pill.y - 6.0 * s - card_h else pill.y + pill.h + 6.0 * s;
    const card: palette.Rect = if (show_card) .{ .x = pill.x, .y = @round(card_y), .w = pill.w, .h = @round(card_h) } else .{ .x = pill.x, .y = pill.y };
    return .{ .pill = pill, .avatar = avatar_rect, .meter = meter, .settings = settings, .captions = captions, .mute = mute, .end = end, .card = card };
}

fn registerLivePillHits(state: *runtime.AppState, geometry: Geometry) void {
    const layout = livePillLayout(state, geometry) orelse return;
    const companion = &state.companion_controller;
    companion.addHit(layout.pill, .live_pill);
    if (layout.card.h > 0.0) companion.addHit(layout.card, .live_pill);
    if (liveSpeaking(state)) companion.addHit(layout.avatar, .live_interrupt);
    if (layout.settings.w > 0.0) companion.addHit(layout.settings, .live_settings);
    if (layout.captions.w > 0.0) companion.addHit(layout.captions, .live_captions);
    if (layout.mute.w > 0.0) companion.addHit(layout.mute, .live_mute);
    companion.addHit(layout.end, .live_end);
}

fn renderLivePill(state: *runtime.AppState, geometry: Geometry) void {
    const layout = livePillLayout(state, geometry) orelse return;
    const s = companionScale();
    const chrome = theme.companionChrome();
    const live = state.live_voice.presentation();
    const pill = layout.pill;
    const radius = pill.h * 0.5;
    // A floating bar: soft shadow, one bordered surface.
    queueRoundedRectClipped(state, offsetRect(pill, 0.0, 4.0 * s), color(theme.scrim(0.22)), radius, geometry.window);
    queuePanel(state, pill, color(chrome.surface_deep), color(chrome.border), radius, 1.0 * s);

    // Avatar: the companion in a round well, accent-ringed while it speaks.
    const speaking = live.phase == .live and live.activity == .speaking;
    const well = layout.avatar;
    queuePanel(state, well, color(opaqueOver(chrome.surface_deep, chrome.ready_fill)), color(if (speaking) chrome.accent else hairline()), well.w * 0.5, 1.0 * s);
    const appearance = activeAppearance(state);
    const inset = well.w * 0.14;
    const slot: palette.Rect = .{ .x = well.x + inset, .y = well.y + inset, .w = well.w - inset * 2.0, .h = well.h - inset * 2.0 };
    drawAvatar(state, avatarInSlot(slot, appearance.look), state.companion_controller.visualState(), appearance);

    if (live.error_message) |message| if (!live.active()) {
        const text_w = layout.meter.w;
        const font = 11.5 * s;
        queueText(state, .{ .x = layout.meter.x, .y = pill.y + (pill.h - font * 1.4) * 0.5, .w = text_w, .h = font * 1.4 }, truncatedText(state, .ui, font, text_w, message), color(chrome.failure_fg), font, pill);
        renderPillButton(state, layout.end, NF_MD_CLOSE, .plain);
        return;
    };

    renderLiveMeter(state, layout.meter, live);
    const menu_open = state.companion_controller.menu == .live_settings;
    renderPillButton(state, layout.settings, NF_MD_COG, if (menu_open) .selected else .plain);
    renderPillButton(state, layout.captions, NF_MD_CLOSED_CAPTION, if (state.companion_controller.live_captions_shown) .selected else .plain);
    renderPillButton(state, layout.mute, if (live.muted) NF_MD_MICROPHONE_OFF else NF_MD_MICROPHONE, if (live.muted) .warning else .plain);
    renderPillButton(state, layout.end, NF_MD_CLOSE, .danger);
    if (layout.card.h > 0.0) renderLiveCaptionsCard(state, layout.card, live);
}

const PillButtonTone = enum { plain, selected, warning, danger };

fn renderPillButton(state: *runtime.AppState, rect: palette.Rect, glyph: []const u8, tone: PillButtonTone) void {
    if (rect.w <= 0.0 or rect.h <= 0.0) return;
    const s = companionScale();
    const chrome = theme.companionChrome();
    const white: [4]f32 = .{ 1.0, 1.0, 1.0, 1.0 };
    const fill, const ring, const fg = switch (tone) {
        .plain => .{ opaqueOver(chrome.surface_deep, chrome.menu_hover), hairline(), chrome.text_muted },
        .selected => .{ opaqueOver(chrome.surface_deep, chrome.menu_selected), chrome.accent, chrome.accent },
        .warning => .{ opaqueOver(chrome.surface_deep, chrome.failure_card), opaqueOver(chrome.surface_deep, chrome.failure_border), chrome.failure_fg },
        .danger => .{ chrome.danger, chrome.danger, white },
    };
    queuePanel(state, rect, color(fill), color(ring), rect.w * 0.5, 1.0 * s);
    const icon = rect.w * 0.46;
    queueIcon(state, .{ .x = rect.x + (rect.w - icon) * 0.5, .y = rect.y + (rect.h - icon) * 0.5, .w = icon, .h = icon }, glyph, color(fg), rect);
}

/// A row of dots that rise into a waveform with the loudness of whoever is
/// talking (accent for the companion, muted for you); a single travelling
/// dot while connecting.
fn renderLiveMeter(state: *runtime.AppState, rect: palette.Rect, live: live_voice.Presentation) void {
    if (rect.w < 20.0) return;
    const s = companionScale();
    const chrome = theme.companionChrome();
    const dot = @max(@round(4.0 * s), 2.0);
    const step = dot + @max(@round(4.0 * s), 2.0);
    const count: usize = @intFromFloat(@max(@floor((rect.w + step - dot) / step), 1.0));
    const span = @as(f32, @floatFromInt(count)) * step - (step - dot);
    const x0 = @round(rect.x + (rect.w - span) * 0.5);
    const mid = rect.y + rect.h * 0.5;
    const now_ms: f32 = @floatFromInt(@mod(@divTrunc(profiler.nowNs(), std.time.ns_per_ms), 100_000));
    const speaking = live.phase == .live and live.activity == .speaking;
    const level = std.math.clamp(if (speaking) live.output_level else if (live.muted) 0.0 else live.input_level, 0.0, 1.0);
    const tint = if (speaking) chrome.accent else if (live.phase == .live and !live.muted) chrome.text_muted else chrome.text_subtle;
    const travelling = @as(usize, @intFromFloat(now_ms / 90.0)) % count;
    for (0..count) |index| {
        const t = @as(f32, @floatFromInt(index)) / @as(f32, @floatFromInt(@max(count - 1, 1)));
        // Taller in the middle; a slow ripple keeps neighbouring dots distinct.
        const envelope = 1.0 - @abs(t - 0.5) * 1.4;
        const ripple = 0.65 + 0.35 * @sin(@as(f32, @floatFromInt(index)) * 1.9 + now_ms / 120.0);
        var h = dot + level * envelope * ripple * (rect.h * 0.55);
        var fill = tint;
        if (live.phase == .connecting or live.phase == .reconnecting) {
            h = dot;
            fill = if (index == travelling) chrome.accent else chrome.text_subtle;
        }
        const x = x0 + @as(f32, @floatFromInt(index)) * step;
        queueRoundedRect(state, .{ .x = x, .y = mid - h * 0.5, .w = dot, .h = h }, color(fill), dot * 0.5);
    }
}

// Captions card under the pill: the newest two spoken lines.
fn renderLiveCaptionsCard(state: *runtime.AppState, rect: palette.Rect, live: live_voice.Presentation) void {
    const s = companionScale();
    const chrome = theme.companionChrome();
    queuePanel(state, rect, color(chrome.surface_deep), color(chrome.border), 12.0 * s, 1.0 * s);
    const font = LIVE_CAPTION_FONT * s;
    const line_h = font * 1.4;
    const text_w = @max(rect.w - 24.0 * s, 0.0);
    var y = rect.y + 8.0 * s;
    if (live.caption_count == 0) {
        const hint = if (live.phase != .live) live.label() else if (!live.echo_cancel) "No echo cancellation: use headphones to interrupt by voice." else if (live.muted) "Muted. Unmute to talk." else "Listening. Speak naturally.";
        queueText(state, .{ .x = rect.x + 12.0 * s, .y = y, .w = text_w, .h = line_h }, truncatedText(state, .ui, font, text_w, hint), color(chrome.text_subtle), font, rect);
        return;
    }
    const first = live.caption_count -| 2;
    for (live.captions[first..live.caption_count]) |caption| {
        const who = if (caption.user) "You" else state.companion_controller.identity.name.slice();
        const line = framePrint(state, "{s}: {s}", .{ who, singleLineText(state, caption.text) });
        queueText(state, .{ .x = rect.x + 12.0 * s, .y = y, .w = text_w, .h = line_h }, truncatedTail(state, font, text_w, line), color(if (caption.user) chrome.text_muted else chrome.text), font, rect);
        y += line_h;
    }
}

fn livePillTooltipAt(state: *runtime.AppState, geometry: Geometry, x: f32, y: f32) ?struct { target: palette.Rect, label: []const u8 } {
    const layout = livePillLayout(state, geometry) orelse return null;
    const live = state.live_voice.presentation();
    const companion = &state.companion_controller;
    if (pointInRect(layout.end, x, y)) return .{ .target = layout.end, .label = if (live.active()) "End · Ctrl+Alt+Space" else "Dismiss" };
    if (pointInRect(layout.mute, x, y)) return .{ .target = layout.mute, .label = if (live.muted) "Unmute · Ctrl+Alt+M" else "Mute · Ctrl+Alt+M" };
    if (pointInRect(layout.captions, x, y)) return .{ .target = layout.captions, .label = if (companion.live_captions_shown) "Hide captions" else "Show captions" };
    if (pointInRect(layout.settings, x, y)) return .{ .target = layout.settings, .label = "Voice settings" };
    if (pointInRect(layout.avatar, x, y)) {
        const name = companion.identity.name.slice();
        return .{ .target = layout.avatar, .label = if (liveSpeaking(state)) framePrint(state, "{s} · click to interrupt", .{name}) else framePrint(state, "{s} · {s}", .{ name, live.label() }) };
    }
    return null;
}

fn renderLivePillTooltip(state: *runtime.AppState, geometry: Geometry) void {
    const tip = livePillTooltipAt(state, geometry, state.transcript_controller.palette_mouse_x, state.transcript_controller.palette_mouse_y) orelse return;
    renderTooltip(state, geometry.window, tip.target, tip.label);
}

// ---- Live voice settings popover -------------------------------------------------

const LIVE_VOICE_ROW_HEIGHT: f32 = 30.0;
/// Voice rows shown before the list scrolls; the half row hints at more.
const LIVE_VOICE_VISIBLE_ROWS: f32 = 7.5;

const LiveSettingsLayout = struct {
    menu: palette.Rect,
    providers: [live_voice.Settings.MAX_PROVIDERS]palette.Rect,
    provider_count: usize,
    voice_title: palette.Rect,
    /// Scrolling viewport of the active provider's voices (rows: `liveVoiceRowRect`).
    voice_list: palette.Rect,
    voice_count: usize,
    note: palette.Rect,
};

fn liveSettingsLayout(state: *runtime.AppState, geometry: Geometry) ?LiveSettingsLayout {
    const pill = livePillLayout(state, geometry) orelse return null;
    const s = companionScale();
    const settings = &state.live_voice.settings;
    const companion = &state.companion_controller;
    var layout: LiveSettingsLayout = undefined;
    const docked = companion.visibility != .sidecar_open;
    const area = if (docked) geometry.window else geometry.panel;
    const w = @min(300.0 * s, area.w - 24.0 * s);
    const x = std.math.clamp(pill.settings.x + pill.settings.w * 0.5 - w * 0.5, area.x + 12.0 * s, @max(area.x + area.w - 12.0 * s - w, area.x));
    const above = if (pill.card.h > 0.0) pill.card.y else pill.pill.y;
    // Height the popover may take where it opens: above the card (docked) or below the pill.
    const room = if (docked) above - 6.0 * s - (area.y + 8.0 * s) else area.y + area.h - 8.0 * s - (pill.pill.y + pill.pill.h + 6.0 * s);
    // Laid out from y = 0, then placed below the pill (open) or above its card (docked).
    const top: f32 = 0.0;
    var y = top + 34.0 * s;
    layout.provider_count = if (settings.loaded) settings.listing.count else 0;
    for (0..layout.provider_count) |index| {
        layout.providers[index] = .{ .x = x + 6.0 * s, .y = y, .w = w - 12.0 * s, .h = 30.0 * s };
        y += 30.0 * s;
    }
    layout.voice_count = 0;
    layout.voice_title = .{ .x = x + 14.0 * s, .y = y + 8.0 * s, .w = w - 28.0 * s, .h = 16.0 * s };
    layout.voice_list = .{ .x = x + 6.0 * s, .y = y, .w = w - 12.0 * s, .h = 0.0 };
    companion.live_voice_max_scroll = 0.0;
    if (settings.activeIndex()) |active| {
        const provider = &settings.listing.providers[active];
        layout.voice_count = provider.voice_count;
        if (layout.voice_count > 0) {
            y += 30.0 * s;
            const row_h = LIVE_VOICE_ROW_HEIGHT * s;
            const full_h = @as(f32, @floatFromInt(layout.voice_count)) * row_h;
            // Below the list: a gap and the note line.
            const fits = room - (y - top) - 4.0 * s - 30.0 * s;
            const list_h = @min(full_h, @max(@min(LIVE_VOICE_VISIBLE_ROWS * row_h, fits), 2.5 * row_h));
            layout.voice_list = .{ .x = x + 6.0 * s, .y = y, .w = w - 12.0 * s, .h = list_h };
            y += list_h + 4.0 * s;
            companion.live_voice_max_scroll = full_h - list_h;
            if (companion.live_voice_reveal) {
                companion.live_voice_reveal = false;
                if (provider.voiceIndex()) |chosen| {
                    // Centre the chosen voice when it starts out of view.
                    const row_top = @as(f32, @floatFromInt(chosen)) * row_h;
                    if (row_top + row_h > list_h) companion.live_voice_scroll_y = row_top - (list_h - row_h) * 0.5;
                }
            }
        }
    }
    companion.live_voice_scroll_y = std.math.clamp(companion.live_voice_scroll_y, 0.0, companion.live_voice_max_scroll);
    layout.note = .{ .x = x + 14.0 * s, .y = y + 6.0 * s, .w = w - 28.0 * s, .h = 16.0 * s };
    layout.menu = .{ .x = x, .y = top, .w = w, .h = y + 30.0 * s - top };
    const place_y = if (docked) @max(above - 6.0 * s - layout.menu.h, area.y + 8.0 * s) else pill.pill.y + pill.pill.h + 6.0 * s;
    const dy = place_y - top;
    layout.menu.y += dy;
    layout.voice_title.y += dy;
    layout.voice_list.y += dy;
    layout.note.y += dy;
    for (layout.providers[0..layout.provider_count]) |*rect| rect.y += dy;
    return layout;
}

/// Unclipped rect of voice row `index` at the current scroll.
fn liveVoiceRowRect(state: *const runtime.AppState, layout: LiveSettingsLayout, index: usize) palette.Rect {
    const row_h = LIVE_VOICE_ROW_HEIGHT * companionScale();
    return .{ .x = layout.voice_list.x, .y = layout.voice_list.y + @as(f32, @floatFromInt(index)) * row_h - state.companion_controller.live_voice_scroll_y, .w = layout.voice_list.w, .h = row_h };
}

/// Hits plus keyboard stops: choosable providers, then every voice. Voice
/// stops keep their unclipped rects so focus can reach rows scrolled away.
fn registerLiveSettingsHits(state: *runtime.AppState, geometry: Geometry) void {
    const companion = &state.companion_controller;
    const layout = liveSettingsLayout(state, geometry) orelse {
        companion.closeMenu();
        return;
    };
    companion.sheet.stop_count = 0;
    companion.addHit(geometry.window, .menu_dismiss);
    // The pill stays usable above the popover (settings button closes it).
    registerLivePillHits(state, geometry);
    companion.addHit(layout.menu, .body);
    const settings = &state.live_voice.settings;
    for (layout.providers[0..layout.provider_count], 0..) |rect, index| {
        if (settings.listing.providers[index].configured) addMenuHit(companion, rect, .live_provider, index);
    }
    for (0..layout.voice_count) |index| {
        const row = liveVoiceRowRect(state, layout, index);
        if (intersectRects(row, layout.voice_list)) |visible| companion.addIndexedHit(visible, .live_voice, index);
        companion.sheet.addStop(.{ .action = .live_voice, .index = index, .rect = row, .scrolls = true });
    }
}

/// Scrolls the voice list so a keyboard-focused voice is fully visible.
fn scrollLiveVoiceFocusIntoView(state: *runtime.AppState) void {
    const companion = &state.companion_controller;
    if (companion.menu != .live_settings) return;
    const focus = companion.sheet.focus orelse return;
    if (focus.action != .live_voice) return;
    const layout = liveSettingsLayout(state, computeGeometry(state, companion.frame_width, companion.frame_height)) orelse return;
    const row_h = LIVE_VOICE_ROW_HEIGHT * companionScale();
    const row_top = @as(f32, @floatFromInt(focus.index)) * row_h;
    if (row_top < companion.live_voice_scroll_y) companion.live_voice_scroll_y = row_top;
    if (row_top + row_h > companion.live_voice_scroll_y + layout.voice_list.h) companion.live_voice_scroll_y = row_top + row_h - layout.voice_list.h;
    companion.live_voice_scroll_y = std.math.clamp(companion.live_voice_scroll_y, 0.0, companion.live_voice_max_scroll);
}

// Live voice popover: provider rows, then the active provider's voices as a
// scrolling list (name, short description, ✓ on the chosen one).
fn renderLiveSettings(state: *runtime.AppState, geometry: Geometry) void {
    const layout = liveSettingsLayout(state, geometry) orelse return;
    const s = companionScale();
    const chrome = theme.companionChrome();
    const settings = &state.live_voice.settings;
    const companion = &state.companion_controller;
    renderMenuSurface(state, layout.menu);
    const menu = layout.menu;
    queueBoldText(state, .{ .x = menu.x + 14.0 * s, .y = menu.y + 10.0 * s, .w = menu.w - 28.0 * s, .h = 17.0 * s }, "Live voice", color(chrome.text), 12.5 * s, menu);
    if (!settings.loaded) {
        const message = settings.error_message orelse "Loading voices…";
        queueText(state, .{ .x = menu.x + 14.0 * s, .y = layout.note.y, .w = layout.note.w, .h = 16.0 * s }, truncatedText(state, .ui, 11.0 * s, layout.note.w, message), color(chrome.text_muted), 11.0 * s, menu);
        return;
    }
    const mouse_x = state.transcript_controller.palette_mouse_x;
    const mouse_y = state.transcript_controller.palette_mouse_y;
    const active = settings.activeIndex();
    for (layout.providers[0..layout.provider_count], 0..) |row, index| {
        const provider = &settings.listing.providers[index];
        const selected = active != null and active.? == index;
        if (selected) queueRoundedRectClipped(state, row, color(opaqueOver(chrome.surface_deep, chrome.menu_selected)), 7.0 * s, menu);
        const focused = companion.sheet.focus_visible and companion.sheet.focusIs(.live_provider, index);
        if (focused) renderFocusRing(state, row, 7.0 * s);
        const label_w = @max(row.w - 70.0 * s, 0.0);
        queueText(state, .{ .x = row.x + 10.0 * s, .y = row.y + (row.h - 17.0 * s) * 0.5, .w = label_w, .h = 17.0 * s }, truncatedText(state, .ui, 12.0 * s, label_w, provider.label.slice()), color(if (provider.configured) chrome.text else chrome.text_subtle), 12.0 * s, menu);
        const trailing: []const u8 = if (selected) "✓" else if (!provider.configured) "No key" else "";
        if (trailing.len > 0) {
            const tw = text_measure.textWidth(.ui, 11.0 * s, trailing);
            queueText(state, .{ .x = row.x + row.w - 10.0 * s - tw, .y = row.y + (row.h - 16.0 * s) * 0.5, .w = tw + 1.0, .h = 16.0 * s }, trailing, color(if (selected) chrome.accent else chrome.text_subtle), 11.0 * s, menu);
        }
    }
    if (active) |provider_index| if (layout.voice_count > 0) {
        const provider = &settings.listing.providers[provider_index];
        const list = layout.voice_list;
        queueBoldText(state, layout.voice_title, framePrint(state, "VOICE · {d}", .{layout.voice_count}), color(chrome.text_subtle), 10.0 * s, menu);
        const chosen = provider.voiceIndex();
        const check_w = 22.0 * s;
        for (0..layout.voice_count) |index| {
            const row = liveVoiceRowRect(state, layout, index);
            if (row.y + row.h < list.y or row.y > list.y + list.h) continue;
            const voice = &provider.voices[index];
            const selected = chosen != null and chosen.? == index;
            const hovered = pointInRect(list, mouse_x, mouse_y) and pointInRect(row, mouse_x, mouse_y);
            if (selected or hovered) queueRoundedRectClipped(state, row, color(sheetControlFill(selected, hovered)), 7.0 * s, list);
            const text_y = row.y + (row.h - 17.0 * s) * 0.5;
            const avail = @max(row.w - 20.0 * s - check_w, 0.0);
            const name = truncatedText(state, .ui_bold, 12.0 * s, avail, voice.name.slice());
            const name_w = text_measure.textWidth(.ui_bold, 12.0 * s, name);
            queueBoldText(state, .{ .x = row.x + 10.0 * s, .y = text_y, .w = name_w + 1.0, .h = 17.0 * s }, name, color(chrome.text), 12.0 * s, list);
            // The description takes what the name leaves, else it is dropped.
            const desc_x = row.x + 10.0 * s + name_w + 8.0 * s;
            const desc_w = row.x + 10.0 * s + avail - desc_x;
            if (voice.description.len > 0 and desc_w > 24.0 * s) {
                queueText(state, .{ .x = desc_x, .y = row.y + (row.h - 16.0 * s) * 0.5, .w = desc_w, .h = 16.0 * s }, truncatedText(state, .ui, 11.0 * s, desc_w, voice.description.slice()), color(chrome.text_subtle), 11.0 * s, list);
            }
            if (selected) queueText(state, .{ .x = row.x + row.w - check_w, .y = text_y, .w = 14.0 * s, .h = 17.0 * s }, "✓", color(chrome.accent), 12.0 * s, list);
            if (companion.sheet.focus_visible and companion.sheet.focusIs(.live_voice, index)) renderFocusRing(state, row, 7.0 * s);
        }
        // Scroll thumb when the list overflows.
        if (companion.live_voice_max_scroll > 0.0) {
            const full_h = list.h + companion.live_voice_max_scroll;
            const thumb_h = @max(list.h * list.h / full_h, 18.0 * s);
            const thumb_y = list.y + (list.h - thumb_h) * (companion.live_voice_scroll_y / companion.live_voice_max_scroll);
            queueRoundedRect(state, .{ .x = @round(list.x + list.w + 1.0 * s), .y = thumb_y, .w = @max(@round(3.0 * s), 2.0), .h = thumb_h }, color(chrome.border), 1.5 * s);
        }
    };
    const note = settings.error_message orelse if (settings.saving) "Saving…" else if (state.live_voice.engine != null) "Changes restart the call." else "Used for your next call.";
    queueText(state, .{ .x = layout.note.x, .y = layout.note.y, .w = layout.note.w, .h = 16.0 * s }, truncatedText(state, .ui, 10.5 * s, layout.note.w, note), color(chrome.text_subtle), 10.5 * s, menu);
}

/// Keeps the end of a growing caption visible: drops leading words.
fn truncatedTail(state: *runtime.AppState, font: f32, max_width: f32, text: []const u8) []const u8 {
    if (text_measure.textWidth(.ui, font, text) <= max_width) return text;
    // Start near where the visible tail could begin, then walk word by word.
    const approx_chars: usize = @intFromFloat(@max(max_width / @max(font * 0.4, 1.0), 1.0));
    var start: usize = text.len -| approx_chars;
    while (start < text.len) {
        const next = std.mem.indexOfScalarPos(u8, text, start + 1, ' ') orelse break;
        start = next;
        const tail = framePrint(state, "…{s}", .{text[start..]});
        if (text_measure.textWidth(.ui, font, tail) <= max_width) return tail;
    }
    return truncatedText(state, .ui, font, max_width, text);
}

fn singleLineText(state: *runtime.AppState, text: []const u8) []const u8 {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    var needs_copy = false;
    for (trimmed, 0..) |byte, index| {
        if (byte == '\n' or byte == '\r' or byte == '\t' or
            (byte == ' ' and index + 1 < trimmed.len and trimmed[index + 1] == ' '))
        {
            needs_copy = true;
            break;
        }
    }
    if (!needs_copy) return trimmed;
    const buffer = state.palette_frame_text_arena.allocator().alloc(u8, trimmed.len) catch return trimmed;
    var length: usize = 0;
    var pending_space = false;
    for (trimmed) |byte| {
        if (byte == ' ' or byte == '\t' or byte == '\n' or byte == '\r') {
            pending_space = length > 0;
            continue;
        }
        if (pending_space) {
            buffer[length] = ' ';
            length += 1;
            pending_space = false;
        }
        buffer[length] = byte;
        length += 1;
    }
    return buffer[0..length];
}

// Measured single-line truncation: binary-search the widest UTF-8-safe prefix
// that fits beside an ellipsis. Guessed character widths are banned, so every
// probe goes through the shared text metrics.
fn truncatedText(state: *runtime.AppState, role: palette.FontRole, font_size: f32, max_width: f32, text: []const u8) []const u8 {
    if (text.len == 0 or max_width <= 0.0) return text;
    if (text_measure.textWidth(role, font_size, text) <= max_width) return text;
    const ellipsis = "…";
    const ellipsis_width = text_measure.textWidth(role, font_size, ellipsis);
    var low: usize = 0;
    var high: usize = text.len - 1;
    var best: usize = 0;
    while (low <= high) {
        const mid = low + (high - low) / 2;
        const candidate = utf8FloorIndex(text, mid);
        if (text_measure.textWidth(role, font_size, text[0..candidate]) + ellipsis_width <= max_width) {
            best = @max(best, candidate);
            low = mid + 1;
        } else {
            if (mid == 0) break;
            high = mid - 1;
        }
    }
    if (best == 0) return ellipsis;
    return framePrint(state, "{s}{s}", .{ text[0..best], ellipsis });
}

// Steps an index back to the nearest UTF-8 sequence start so truncation never
// splits a codepoint.
fn utf8FloorIndex(text: []const u8, index: usize) usize {
    var floor = index;
    while (floor > 0 and (text[floor] & 0xC0) == 0x80) floor -= 1;
    return floor;
}

fn companionScale() f32 {
    return theme.companionScaleFactor();
}

fn companionScaled(value: f32) f32 {
    return value * companionScale();
}

fn surface() [4]f32 {
    return theme.companionChrome().surface;
}

fn surfaceDeep() [4]f32 {
    return theme.companionChrome().surface_deep;
}

fn hairline() [4]f32 {
    return theme.companionChrome().hairline;
}

fn accentBright() [4]f32 {
    return theme.companionChrome().accent_hi;
}

fn colorsEqual(a: [4]f32, b: [4]f32) bool {
    return a[0] == b[0] and a[1] == b[1] and a[2] == b[2] and a[3] == b[3];
}

fn offsetRect(rect: palette.Rect, x: f32, y: f32) palette.Rect {
    return .{ .x = rect.x + x, .y = rect.y + y, .w = rect.w, .h = rect.h };
}

fn expandedOffsetRect(rect: palette.Rect, spread: f32, y: f32) palette.Rect {
    return .{ .x = rect.x - spread, .y = rect.y + y - spread, .w = rect.w + spread * 2.0, .h = rect.h + spread * 2.0 };
}

fn unionRects(a: palette.Rect, b: palette.Rect) palette.Rect {
    if (b.w <= 0.0 or b.h <= 0.0) return a;
    if (a.w <= 0.0 or a.h <= 0.0) return b;
    const x = @min(a.x, b.x);
    const y = @min(a.y, b.y);
    return .{ .x = x, .y = y, .w = @max(a.x + a.w, b.x + b.w) - x, .h = @max(a.y + a.h, b.y + b.h) - y };
}

fn rectFitsWindow(rect: palette.Rect, width: f32, height: f32) bool {
    return rect.w > 0.0 and rect.h > 0.0 and rect.x >= 0.0 and rect.y >= 0.0 and rect.x + rect.w <= width and rect.y + rect.h <= height;
}

fn color(value: [4]f32) palette.Color {
    return .{ .r = value[0], .g = value[1], .b = value[2], .a = value[3] };
}

fn queueRect(state: *runtime.AppState, rect: palette.Rect, fill: palette.Color) void {
    state.palette_overlay_batch.rect(state.allocator, snappedRect(nonNegativeRect(rect)), fill) catch |err| log.warn("failed to queue rect: {s}", .{@errorName(err)});
}

fn queueRoundedRect(state: *runtime.AppState, rect: palette.Rect, fill: palette.Color, radius: f32) void {
    state.palette_overlay_batch.roundedRect(state.allocator, nonNegativeRect(rect), fill, radius) catch |err| log.warn("failed to queue rounded rect: {s}", .{@errorName(err)});
}

fn queueRoundedRectClipped(state: *runtime.AppState, rect: palette.Rect, fill: palette.Color, radius: f32, clip: palette.Rect) void {
    state.palette_overlay_batch.roundedRectClipped(state.allocator, nonNegativeRect(rect), fill, radius, nonNegativeRect(clip)) catch |err| log.warn("failed to queue clipped rect: {s}", .{@errorName(err)});
}

// Bordered chrome primitive. Palette border-only commands carry a
// transparent-white fill, and the SDF shader composites every anti-aliased
// border fringe toward that fill color, so bare strokes halo white along all
// corner arcs. Panels instead draw the stroke as a filled underlay with the
// fill inset by the stroke width — two plain fills with correct edge AA.
// Chrome panels snap edges and stroke to whole device pixels so fractional
// display scales cannot smear one-pixel borders across two pixel rows;
// character art passes snap=false to keep its sub-pixel geometry.
fn appendPanel(allocator: std.mem.Allocator, batch: *palette.RenderBatch, rect_in: palette.Rect, fill: palette.Color, stroke: palette.Color, radius_in: f32, width_in: f32, clip_in: ?palette.Rect, snap: bool) !void {
    const rect = if (snap) snappedRect(nonNegativeRect(rect_in)) else nonNegativeRect(rect_in);
    if (rect.w <= 0.0 or rect.h <= 0.0) return;
    const width = @min(if (snap) snappedStroke(width_in) else width_in, @min(rect.w, rect.h) * 0.5);
    const radius = @min(radius_in, @min(rect.w, rect.h) * 0.5);
    const inner: palette.Rect = .{ .x = rect.x + width, .y = rect.y + width, .w = @max(rect.w - width * 2.0, 0.0), .h = @max(rect.h - width * 2.0, 0.0) };
    const inner_radius = @max(radius - width, 0.0);
    if (clip_in) |clip_value| {
        const clip = if (snap) snappedRect(nonNegativeRect(clip_value)) else nonNegativeRect(clip_value);
        if (clip.w <= 0.0 or clip.h <= 0.0) return;
        try batch.roundedRectClipped(allocator, rect, stroke, radius, clip);
        if (inner.w > 0.0 and inner.h > 0.0) try batch.roundedRectClipped(allocator, inner, fill, inner_radius, clip);
    } else {
        try batch.roundedRect(allocator, rect, stroke, radius);
        if (inner.w > 0.0 and inner.h > 0.0) try batch.roundedRect(allocator, inner, fill, inner_radius);
    }
}

fn queuePanel(state: *runtime.AppState, rect: palette.Rect, fill: palette.Color, stroke: palette.Color, radius: f32, width: f32) void {
    appendPanel(state.allocator, &state.palette_overlay_batch, rect, fill, stroke, radius, width, null, true) catch |err| log.warn("failed to queue panel: {s}", .{@errorName(err)});
}

fn queuePanelClipped(state: *runtime.AppState, rect: palette.Rect, fill: palette.Color, stroke: palette.Color, radius: f32, width: f32, clip: palette.Rect) void {
    appendPanel(state.allocator, &state.palette_overlay_batch, rect, fill, stroke, radius, width, clip, true) catch |err| log.warn("failed to queue clipped panel: {s}", .{@errorName(err)});
}

// Translucent theme washes assumed painter-order compositing over the surface
// beneath them; panels draw the stroke below the fill, so each layer is
// pre-flattened to its equivalent opaque color. Visual output is unchanged and
// warning/danger hues are preserved exactly.
fn opaqueOver(backdrop: [4]f32, layer: [4]f32) [4]f32 {
    return theme.mix(backdrop, .{ layer[0], layer[1], layer[2], 1.0 }, layer[3]);
}

// Edges snap independently (rather than snapping width and height) so
// adjacent chrome stays gap-free when fractional display scales produce
// non-integral coordinates.
fn snappedRect(rect: palette.Rect) palette.Rect {
    const x = @round(rect.x);
    const y = @round(rect.y);
    return .{ .x = x, .y = y, .w = @max(@round(rect.x + rect.w) - x, 0.0), .h = @max(@round(rect.y + rect.h) - y, 0.0) };
}

fn snappedStroke(width: f32) f32 {
    return @max(@round(width), 1.0);
}

fn queueText(state: *runtime.AppState, rect: palette.Rect, value: []const u8, fill: palette.Color, font_size: f32, clip: palette.Rect) void {
    state.palette_overlay_batch.roleText(state.allocator, nonNegativeRect(rect), value, fill, font_size, .ui, null, nonNegativeRect(clip)) catch |err| log.warn("failed to queue text: {s}", .{@errorName(err)});
}

fn queueBoldText(state: *runtime.AppState, rect: palette.Rect, value: []const u8, fill: palette.Color, font_size: f32, clip: palette.Rect) void {
    state.palette_overlay_batch.roleText(state.allocator, nonNegativeRect(rect), value, fill, font_size, .ui_bold, null, nonNegativeRect(clip)) catch |err| log.warn("failed to queue bold text: {s}", .{@errorName(err)});
}

fn queueMonoText(state: *runtime.AppState, rect: palette.Rect, value: []const u8, fill: palette.Color, font_size: f32, clip: palette.Rect) void {
    state.palette_overlay_batch.roleText(state.allocator, nonNegativeRect(rect), value, fill, font_size, .mono, null, nonNegativeRect(clip)) catch |err| log.warn("failed to queue mono text: {s}", .{@errorName(err)});
}

fn queueCenteredText(state: *runtime.AppState, rect: palette.Rect, value: []const u8, fill: palette.Color, font_size: f32, role: palette.FontRole, clip: palette.Rect) void {
    const text_w = text_measure.textWidth(role, font_size, value);
    const text_h = font_size * 1.4;
    const centered: palette.Rect = .{
        .x = rect.x + @max((rect.w - text_w) * 0.5, 0.0),
        .y = rect.y + @max((rect.h - text_h) * 0.5, 0.0),
        .w = @min(text_w + 1.0, rect.w),
        .h = @min(text_h, rect.h),
    };
    state.palette_overlay_batch.roleText(state.allocator, nonNegativeRect(centered), value, fill, font_size, role, null, nonNegativeRect(clip)) catch |err| log.warn("failed to queue centered text: {s}", .{@errorName(err)});
}

fn queueTriangle(state: *runtime.AppState, p0: palette.draw.Vec2, p1: palette.draw.Vec2, p2: palette.draw.Vec2, fill: palette.Color) void {
    state.palette_overlay_batch.triangle(state.allocator, p0, p1, p2, fill) catch |err| log.warn("failed to queue triangle: {s}", .{@errorName(err)});
}

fn queueLine(state: *runtime.AppState, from: palette.draw.Vec2, to: palette.draw.Vec2, width: f32, fill: palette.Color) void {
    const dx = to.x - from.x;
    const dy = to.y - from.y;
    const length = @sqrt(dx * dx + dy * dy);
    if (length <= 0.0) return;
    const nx = -dy / length * width * 0.5;
    const ny = dx / length * width * 0.5;
    const a: palette.draw.Vec2 = .{ .x = from.x + nx, .y = from.y + ny };
    const b: palette.draw.Vec2 = .{ .x = to.x + nx, .y = to.y + ny };
    const c: palette.draw.Vec2 = .{ .x = to.x - nx, .y = to.y - ny };
    const d: palette.draw.Vec2 = .{ .x = from.x - nx, .y = from.y - ny };
    queueTriangle(state, a, b, c, fill);
    queueTriangle(state, a, c, d, fill);
}

fn nonNegativeRect(rect: palette.Rect) palette.Rect {
    return .{ .x = rect.x, .y = rect.y, .w = @max(rect.w, 0.0), .h = @max(rect.h, 0.0) };
}

fn pointInRect(rect: palette.Rect, x: f32, y: f32) bool {
    return x >= rect.x and y >= rect.y and x <= rect.x + rect.w and y <= rect.y + rect.h;
}

fn intersectRects(a: palette.Rect, b: palette.Rect) ?palette.Rect {
    const x = @max(a.x, b.x);
    const y = @max(a.y, b.y);
    const right = @min(a.x + a.w, b.x + b.w);
    const bottom = @min(a.y + a.h, b.y + b.h);
    if (right <= x or bottom <= y) return null;
    return .{ .x = x, .y = y, .w = right - x, .h = bottom - y };
}

fn commandEffectiveRect(command: palette.draw.Command) ?palette.Rect {
    if (command.kind == .triangle) return null;
    if (command.clip) |clip| return intersectRects(command.rect, clip);
    if (command.rect.w <= 0.0 or command.rect.h <= 0.0) return null;
    return command.rect;
}

// ---- tests ------------------------------------------------------------------

fn testState(allocator: std.mem.Allocator, state: *runtime.AppState) !void {
    // Fields read by modal key/text routing and new-chat defaults.
    state.folder_browser = .{};
    state.custom_agent_form = .{};
    state.settings_controller.provider_setup = .{};
    // render() steps the panel back to its dock while Settings is open.
    state.settings_controller.modal_visible = false;
    // No chat composer painted: the floating panel keeps its full height.
    state.composer_controller.toolbar_overlay_valid = false;
    state.composer_controller.input_bounds_valid = false;
    state.provider_controller = .{};
    state.codex_model_options = .empty;
    state.questions = .{};
    state.file_search_controller = .{};
    state.allocator = allocator;
    state.app_config = .{ .companion_enabled = true, .workspace_tabs = .disabled };
    state.sidebar_hidden = true;
    state.sidebar_collapsed = true;
    state.project_controller = .{};
    state.companion_controller = controller.init();
    state.companion_schedules = .{};
    state.live_voice = .{};
    state.companion_roster = .{};
    state.companion_sync = .{};
    state.linked_chats = .{};
    state.runtime_service = null;
    state.remote_companion_sync = .{};
    state.companion_remote_frame_revision = 0;
    state.companion_restore_chat_focus = false;
    state.companion_controller.identity.name.set("Juniper");
    state.companion_controller.identity.brain.set("Claude · Opus");
    state.companion_controller.identity.count = 1;
    state.companion_composer = @TypeOf(state.companion_composer).init();
    state.palette_overlay_batch = .{};
    state.palette_frame_text_arena = std.heap.ArenaAllocator.init(allocator);
    var project = try runtime.Project.init(allocator, "companion-ui", "Companion UI", "/tmp/companion-ui", 0);
    state.project_controller.projects.append(allocator, project) catch |err| {
        project.deinit(allocator);
        return err;
    };
}

fn countHits(state: *const runtime.AppState, action: controller.HitAction) usize {
    var count: usize = 0;
    for (state.companion_controller.hits[0..state.companion_controller.hit_count]) |hit| {
        if (hit.action == action) count += 1;
    }
    return count;
}

fn deinitTestState(allocator: std.mem.Allocator, state: *runtime.AppState) void {
    state.file_search_controller.deinit(allocator);
    state.questions.deinit(allocator);
    state.codex_model_options.deinit(allocator);
    for (state.project_controller.projects.items) |*project| project.deinit(allocator);
    state.project_controller.projects.deinit(allocator);
    state.companion_sync.deinit();
    state.remote_companion_sync.deinit(allocator);
    state.companion_controller.memory_docs.deinit(allocator);
    state.companion_composer.deinit(allocator);
    state.palette_overlay_batch.deinit(allocator);
    state.palette_frame_text_arena.deinit();
}

fn addTestCompanion(state: *runtime.AppState, index: usize, id: []const u8, name: []const u8) void {
    const roster = &state.companion_roster;
    roster.entries[index] = .{};
    roster.entries[index].id.set(id);
    roster.entries[index].name.set(name);
    roster.count = @max(roster.count, index + 1);
    roster.loaded = true;
}

fn expectBatchInsideWindow(batch: *const palette.RenderBatch, window: palette.Rect) !void {
    for (batch.commands.items) |command| {
        if (command.clip) |clip| try std.testing.expect(rectFitsWindow(clip, window.w, window.h));
        if (command.kind == .triangle) continue;
        if (commandEffectiveRect(command)) |rect| try std.testing.expect(rectFitsWindow(rect, window.w + 0.5, window.h + 0.5));
    }
}

fn batchHasText(batch: *const palette.RenderBatch, needle: []const u8) bool {
    for (batch.commands.items) |command| {
        if (command.kind != .text) continue;
        if (std.mem.indexOf(u8, command.text, needle) != null) return true;
    }
    return false;
}

test "dock and panel stay inside the window across sizes and scales" {
    const allocator = std.testing.allocator;
    defer theme.applyTheme(1.0);
    inline for (.{
        .{ @as(f32, 1360.0), @as(f32, 860.0), @as(f32, 1.0) },
        .{ @as(f32, 900.0), @as(f32, 700.0), @as(f32, 1.25) },
        .{ @as(f32, 390.0), @as(f32, 760.0), @as(f32, 1.0) },
        .{ @as(f32, 2536.0), @as(f32, 1030.0), @as(f32, 1.5) },
    }) |fixture| {
        theme.applyTheme(fixture[2]);
        var state: runtime.AppState = undefined;
        try testState(allocator, &state);
        defer deinitTestState(allocator, &state);
        const window: palette.Rect = .{ .w = fixture[0], .h = fixture[1] };

        render(&state, fixture[0], fixture[1]);
        try expectBatchInsideWindow(&state.palette_overlay_batch, window);
        // A quiet bubble carries no text at all.
        try std.testing.expect(!batchHasText(&state.palette_overlay_batch, "Juniper"));
        try std.testing.expect(!batchHasText(&state.palette_overlay_batch, "Ready when you are"));

        state.palette_overlay_batch.clear();
        state.companion_controller.show();
        state.companion_controller.settleTransition();
        render(&state, fixture[0], fixture[1]);
        try expectBatchInsideWindow(&state.palette_overlay_batch, window);
        try std.testing.expect(batchHasText(&state.palette_overlay_batch, "Hi, I'm Juniper."));
    }
}

test "panel shows the inbox, the crew, and a status that counts what needs the user" {
    const allocator = std.testing.allocator;
    theme.applyTheme(1.0);
    var state: runtime.AppState = undefined;
    try testState(allocator, &state);
    defer deinitTestState(allocator, &state);

    var inbox: [1]controller.ChatRow = .{.{ .attention = .approval }};
    inbox[0].title.set("Fix auth tests");
    inbox[0].detail.set("verde · Run zig build test");
    state.companion_controller.setInbox(&inbox);
    var crew: [2]controller.ChatRow = .{ .{ .attention = .running }, .{ .attention = .done } };
    crew[0].title.set("Update docs");
    crew[0].provider.set("codex");
    crew[1].title.set("Bump deps");
    state.companion_controller.setCrew(&crew);

    render(&state, 1360.0, 860.0);
    try std.testing.expect(batchHasText(&state.palette_overlay_batch, "1 thing needs you"));
    try std.testing.expectEqual(controller.Pose.approval, state.companion_controller.visualState().pose);

    state.palette_overlay_batch.clear();
    state.companion_controller.show();
    state.companion_controller.settleTransition();
    render(&state, 1360.0, 860.0);
    try std.testing.expect(batchHasText(&state.palette_overlay_batch, "NEEDS YOU · 1"));
    try std.testing.expect(batchHasText(&state.palette_overlay_batch, "Needs approval: Fix auth tests"));
    // The crew starts as its one-line summary; rows wait for a click.
    try std.testing.expect(batchHasText(&state.palette_overlay_batch, "CREW · 2 — 1 running · 1 done"));
    try std.testing.expect(!batchHasText(&state.palette_overlay_batch, "Update docs"));

    var geometry = computeGeometry(&state, 1360.0, 860.0);
    registerHits(&state, geometry);
    const inbox_row = rowRect(geometry.inbox, 0, INBOX_ROW_HEIGHT);
    const hit = state.companion_controller.hitEntryAt(inbox_row.x + 4.0, inbox_row.y + 4.0).?;
    try std.testing.expectEqual(controller.HitAction.inbox_open, hit.action);
    const header = crewHeaderRect(geometry.crew);
    try std.testing.expectEqual(controller.HitAction.crew_toggle, state.companion_controller.hitAt(header.x + 4.0, header.y + 4.0).?);
    try std.testing.expect(geometry.conversation.y >= geometry.crew.y + geometry.crew.h);

    // Open: the running row, then the done fold; clicking a row opens it.
    state.companion_controller.toggleCrewList();
    geometry = computeGeometry(&state, 1360.0, 860.0);
    registerHits(&state, geometry);
    const crew_row = crewLineRect(geometry.crew, 0);
    const crew_hit = state.companion_controller.hitEntryAt(crew_row.x + 4.0, crew_row.y + 4.0).?;
    try std.testing.expectEqual(controller.HitAction.crew_open, crew_hit.action);
    try std.testing.expectEqualStrings("Update docs", state.companion_controller.crew[crew_hit.index].title.slice());
    try std.testing.expect(geometry.conversation.y >= geometry.crew.y + geometry.crew.h);
    state.palette_overlay_batch.clear();
    render(&state, 1360.0, 860.0);
    try std.testing.expect(batchHasText(&state.palette_overlay_batch, "Update docs"));
    try std.testing.expect(batchHasText(&state.palette_overlay_batch, "codex"));
    try std.testing.expect(batchHasText(&state.palette_overlay_batch, "1 done"));
    try std.testing.expect(!batchHasText(&state.palette_overlay_batch, "Bump deps"));
}

test "conversation renders user bubbles, wrapped replies, and tool lines" {
    const allocator = std.testing.allocator;
    theme.applyTheme(1.0);
    var state: runtime.AppState = undefined;
    try testState(allocator, &state);
    defer deinitTestState(allocator, &state);
    state.companion_controller.show();
    state.companion_controller.settleTransition();
    var frame: controller.Frame = .{ .has_thread = true };
    _ = frame.setOwner("companion-ui", "chat-1");
    var user: controller.ActivityItem = .{ .kind = .user, .sequence = 1 };
    user.body.set("Get the web app building again");
    frame.appendActivity(user);
    var tool: controller.ActivityItem = .{ .kind = .tool, .status = .completed, .sequence = 2 };
    tool.author.set("open_chat");
    tool.body.set("codex in verde");
    frame.appendActivity(tool);
    var reply: controller.ActivityItem = .{ .kind = .assistant, .sequence = 3 };
    reply.body.set("**On it.** I opened a `codex` chat in verde.\n\n- It is running the build\n- I will report back");
    frame.appendActivity(reply);
    state.companion_controller.setFrame(frame);

    render(&state, 1360.0, 860.0);
    try std.testing.expect(batchHasText(&state.palette_overlay_batch, "Get the web app building again"));
    try std.testing.expect(batchHasText(&state.palette_overlay_batch, "On it. I opened a codex chat in verde."));
    try std.testing.expect(batchHasText(&state.palette_overlay_batch, "• It is running the build"));
    try std.testing.expect(batchHasText(&state.palette_overlay_batch, "open_chat · codex in verde"));
    try std.testing.expect(!batchHasText(&state.palette_overlay_batch, "**"));
}

test "focus rings outline the control instead of covering it" {
    const allocator = std.testing.allocator;
    theme.applyTheme(1.0);
    var state: runtime.AppState = undefined;
    try testState(allocator, &state);
    defer deinitTestState(allocator, &state);

    renderFocusRing(&state, .{ .x = 100.0, .y = 50.0, .w = 60.0, .h = 24.0 }, 6.0);
    const commands = state.palette_overlay_batch.commands.items;
    try std.testing.expectEqual(@as(usize, 1), commands.len);
    const ring = commands[0];
    // No fill: a painted fill or a stroke drawn as a full rect hides the label.
    try std.testing.expectEqual(@as(f32, 0.0), ring.color.a);
    try std.testing.expect(ring.border_width > 0.0);
    try std.testing.expect(ring.border_color != null);
    try std.testing.expect(ring.rect.x < 100.0 and ring.rect.x + ring.rect.w > 160.0);
}

test "menus register their rows above a dismiss layer" {
    const allocator = std.testing.allocator;
    theme.applyTheme(1.0);
    var state: runtime.AppState = undefined;
    try testState(allocator, &state);
    defer deinitTestState(allocator, &state);
    state.companion_controller.show();
    state.companion_controller.settleTransition();
    state.companion_controller.roster_row_count = 2;
    state.companion_controller.roster_rows[0] = .{ .active = true };
    state.companion_controller.roster_rows[0].name.set("Juniper");
    state.companion_controller.roster_rows[1] = .{ .appearance = .{ .look = .wren } };
    state.companion_controller.roster_rows[1].name.set("Otto");
    state.companion_controller.identity.count = 2;
    state.companion_controller.openMenu(.companions);

    const geometry = computeGeometry(&state, 1360.0, 860.0);
    registerHits(&state, geometry);
    const layout = companionMenuLayout(&state, geometry);
    const row_hit = state.companion_controller.hitEntryAt(layout.rows[1].x + 4.0, layout.rows[1].y + 4.0).?;
    try std.testing.expectEqual(controller.HitAction.menu_select_companion, row_hit.action);
    try std.testing.expectEqual(@as(usize, 1), row_hit.index);
    try std.testing.expectEqual(controller.HitAction.menu_edit, state.companion_controller.hitAt(layout.edit.x + 4.0, layout.edit.y + 4.0).?);
    try std.testing.expectEqual(controller.HitAction.menu_new_companion, state.companion_controller.hitAt(layout.new_companion.x + 4.0, layout.new_companion.y + 4.0).?);
    try std.testing.expectEqual(controller.HitAction.menu_remove, state.companion_controller.hitAt(layout.remove.x + 4.0, layout.remove.y + 4.0).?);
    try std.testing.expectEqual(controller.HitAction.menu_dismiss, state.companion_controller.hitAt(5.0, 5.0).?);
    // Every row and action is a keyboard stop, in visual order.
    try std.testing.expectEqual(@as(usize, 8), state.companion_controller.sheet.stop_count);
    try std.testing.expectEqual(controller.HitAction.menu_edit, state.companion_controller.sheet.stops[2].action);

    render(&state, 1360.0, 860.0);
    try std.testing.expect(batchHasText(&state.palette_overlay_batch, "Otto"));
    try std.testing.expect(batchHasText(&state.palette_overlay_batch, "Wren"));
    try std.testing.expect(batchHasText(&state.palette_overlay_batch, "+ New companion"));
    try std.testing.expect(batchHasText(&state.palette_overlay_batch, "Edit Juniper…"));
    try std.testing.expect(batchHasText(&state.palette_overlay_batch, "Delete Juniper"));
    try std.testing.expect(batchHasText(&state.palette_overlay_batch, "✎ New conversation"));
}

test "create sheet offers Cubby first and preselected, a name field, brain, and autonomy" {
    const allocator = std.testing.allocator;
    theme.applyTheme(1.0);
    var state: runtime.AppState = undefined;
    try testState(allocator, &state);
    defer deinitTestState(allocator, &state);
    defer resetNameField(allocator);
    state.companion_controller.show();
    state.companion_controller.settleTransition();
    state.companion_controller.frame_width = 1360.0;
    state.companion_controller.frame_height = 860.0;
    openCreateSheet(&state);
    try std.testing.expectEqual(controller.Menu.create, state.companion_controller.menu);
    try std.testing.expectEqual(companion_roster.Look.cubby, state.companion_controller.sheet.appearance.look);
    try std.testing.expectEqual(companion_roster.Autonomy.steady, state.companion_controller.sheet.autonomy);
    try std.testing.expect(state.companion_controller.sheet.focusIs(.sheet_name_field, 0));

    const geometry = computeGeometry(&state, 1360.0, 860.0);
    registerHits(&state, geometry);
    const sheet = &state.companion_controller.sheet;
    // Tab order: name, Suggest, looks, brain, autonomy, then Cancel and Create.
    // Appearance is inline (Cubby adds Shape), then harness and model (none
    // connected in this test state), then autonomy and the buttons.
    const expected = [_]controller.HitAction{ .sheet_name_field, .sheet_name_suggest, .sheet_look, .sheet_shape, .sheet_color, .sheet_color_reset, .sheet_autonomy, .sheet_cancel, .sheet_submit };
    try std.testing.expectEqual(expected.len, sheet.stop_count);
    for (expected, sheet.stops[0..sheet.stop_count]) |action, stop| try std.testing.expectEqual(action, stop.action);
    // Not window-modal: outside the panel nothing is hit.
    try std.testing.expect(state.companion_controller.hitAt(2.0, 2.0) == null);
    try std.testing.expectEqual(palette.platform.CursorShape.text, systemCursorAt(&state, sheet.stops[0].rect.x + 6.0, sheet.stops[0].rect.y + 6.0).?);
    try std.testing.expectEqual(palette.platform.CursorShape.pointer, systemCursorAt(&state, sheet.stops[2].rect.x + 6.0, sheet.stops[2].rect.y + 6.0).?);

    // Typing names it; Tab moves to Suggest, arrows on the look grid pick Sprout.
    try std.testing.expect(handleSheetTextInput(&state, "Juniper"));
    try std.testing.expectEqualStrings("Juniper", name_field.value());
    const tab: palette.event.KeyEvent = .{ .key = .tab };
    try std.testing.expect(handleSheetKeyDown(&state, &tab));
    try std.testing.expect(handleSheetKeyDown(&state, &tab));
    try std.testing.expect(sheet.focusIs(.sheet_look, 0));
    try std.testing.expect(sheet.focus_visible);
    const right: palette.event.KeyEvent = .{ .key = .right };
    try std.testing.expect(handleSheetKeyDown(&state, &right));
    try std.testing.expectEqual(companion_roster.Look.sprout, sheet.appearance.look);
    const down: palette.event.KeyEvent = .{ .key = .down };
    try std.testing.expect(handleSheetKeyDown(&state, &down));
    try std.testing.expectEqual(companion_roster.Look.bolt, sheet.appearance.look);

    render(&state, 1360.0, 860.0);
    try std.testing.expect(batchHasText(&state.palette_overlay_batch, "New companion"));
    try std.testing.expect(batchHasText(&state.palette_overlay_batch, "Pick a look"));
    try std.testing.expect(batchHasText(&state.palette_overlay_batch, "Cubby"));
    try std.testing.expect(batchHasText(&state.palette_overlay_batch, "Meet Juniper →"));
    try std.testing.expect(!batchHasText(&state.palette_overlay_batch, "Works across"));
    try std.testing.expect(!batchHasText(&state.palette_overlay_batch, "New-chat default"));
    try std.testing.expect(batchHasText(&state.palette_overlay_batch, "Harness"));
    try expectBatchInsideWindow(&state.palette_overlay_batch, .{ .w = 1360.0, .h = 860.0 });

    // Cancel with companions left just closes the sheet.
    state.companion_roster.loaded = true;
    state.companion_roster.count = 1;
    activateSheetControl(&state, .sheet_cancel, 0);
    try std.testing.expectEqual(controller.Menu.none, state.companion_controller.menu);
    try std.testing.expectEqual(controller.Visibility.sidecar_open, state.companion_controller.visibility);
}

test "measured wrap keeps words whole and bounds line count" {
    const wrapped = wrapText("one two three four five six seven eight nine ten", 60.0, .ui, 12.0, 3);
    try std.testing.expectEqual(@as(usize, 3), wrapped.count);
    try std.testing.expect(wrapped.truncated);
    for (wrapped.lines[0..wrapped.count]) |line| {
        try std.testing.expect(line.len > 0);
        try std.testing.expect(line[0] != ' ' and line[line.len - 1] != ' ');
    }
    const paragraphs = wrapText("first\n\nsecond", 500.0, .ui, 12.0, 8);
    try std.testing.expectEqual(@as(usize, 3), paragraphs.count);
    try std.testing.expectEqualStrings("", paragraphs.lines[1]);
}

test "every look fits its slot without distortion" {
    const slot: palette.Rect = .{ .x = 10.0, .y = 20.0, .w = 100.0, .h = 40.0 };
    for (companion_roster.Look.all) |look| {
        const rect = avatarInSlot(slot, look);
        const size = avatarSize(look);
        try std.testing.expect(rectInside(rect, slot));
        try std.testing.expectApproxEqAbs(size.w / size.h, rect.w / rect.h, 0.001);
        try std.testing.expectApproxEqAbs(slot.y + slot.h, rect.y + rect.h, 0.001);
    }
}

test "recap offer renders and routes to its own action" {
    const allocator = std.testing.allocator;
    theme.applyTheme(1.0);
    var state: runtime.AppState = undefined;
    try testState(allocator, &state);
    defer deinitTestState(allocator, &state);
    state.companion_controller.noteReturn(45 * 60 * 1000);
    render(&state, 1360.0, 860.0);
    // The collapsed bubble only badges a recap; the panel offers it.
    try std.testing.expect(!batchHasText(&state.palette_overlay_batch, "Welcome back · catch up?"));
    state.palette_overlay_batch.clear();
    state.companion_controller.show();
    state.companion_controller.settleTransition();
    render(&state, 1360.0, 860.0);
    try std.testing.expect(batchHasText(&state.palette_overlay_batch, "Welcome back · away 45 min"));
    const geometry = computeGeometry(&state, 1360.0, 860.0);
    registerHits(&state, geometry);
    try std.testing.expectEqual(controller.HitAction.recap, state.companion_controller.hitAt(geometry.recap.x + 4.0, geometry.recap.y + 4.0).?);
}

test "bubble stays compact, grows a pill only for notifications, and drags inside the window" {
    const allocator = std.testing.allocator;
    theme.applyTheme(1.0);
    var state: runtime.AppState = undefined;
    try testState(allocator, &state);
    defer deinitTestState(allocator, &state);
    const window: palette.Rect = .{ .w = 1360.0, .h = 860.0 };

    var geometry = computeGeometry(&state, window.w, window.h);
    try std.testing.expectEqual(geometry.dock_bubble.w, geometry.dock.w);
    try std.testing.expectEqual(@as(f32, 0.0), geometry.dock_text.w);
    try std.testing.expect(rectInside(geometry.dock_avatar, geometry.dock_bubble));

    var inbox: [1]controller.ChatRow = .{.{ .attention = .approval }};
    inbox[0].title.set("Fix auth tests");
    state.companion_controller.setInbox(&inbox);
    geometry = computeGeometry(&state, window.w, window.h);
    try std.testing.expect(geometry.dock.w > geometry.dock_bubble.w);
    // Bottom-right bubble: the pill grows leftward and the bubble stays put.
    try std.testing.expectApproxEqAbs(geometry.dock.x + geometry.dock.w, geometry.dock_bubble.x + geometry.dock_bubble.w, 0.01);
    render(&state, window.w, window.h);
    try std.testing.expect(batchHasText(&state.palette_overlay_batch, "1 thing needs you"));
    try expectBatchInsideWindow(&state.palette_overlay_batch, window);

    // Drag to the top-left corner: a press that moves past the threshold.
    const companion = &state.companion_controller;
    companion.beginDockPress(geometry.dock_bubble.x + 10.0, geometry.dock_bubble.y + 10.0);
    try std.testing.expect(companion.dragDock(-5000.0, -5000.0, 1.0, dockBoundsAt(window.w, window.h, 1.0)));
    try std.testing.expectEqual(@as(?bool, false), companion.endDockPress());
    try std.testing.expectEqual(controller.Visibility.collapsed_chip, companion.visibility);
    geometry = computeGeometry(&state, window.w, window.h);
    try std.testing.expectApproxEqAbs(DOCK_EDGE_MARGIN, geometry.dock_bubble.x, 0.01);
    try std.testing.expectApproxEqAbs(DOCK_EDGE_MARGIN, geometry.dock_bubble.y, 0.01);
    // Left-side bubble: the pill grows rightward.
    try std.testing.expectApproxEqAbs(geometry.dock.x, geometry.dock_bubble.x, 0.01);
    state.palette_overlay_batch.clear();
    render(&state, window.w, window.h);
    try expectBatchInsideWindow(&state.palette_overlay_batch, window);

    // The bubble's hit still routes to the open action.
    registerHits(&state, geometry);
    try std.testing.expectEqual(controller.HitAction.open, companion.hitAt(geometry.dock_bubble.x + 10.0, geometry.dock_bubble.y + 10.0).?);
}

test "conversation text selects by drag, word, and message and copies across items" {
    const allocator = std.testing.allocator;
    theme.applyTheme(1.0);
    var state: runtime.AppState = undefined;
    try testState(allocator, &state);
    defer deinitTestState(allocator, &state);
    state.companion_controller.show();
    state.companion_controller.settleTransition();
    var frame: controller.Frame = .{ .has_thread = true };
    _ = frame.setOwner("companion-ui", "chat-1");
    var user: controller.ActivityItem = .{ .kind = .user, .sequence = 1 };
    user.body.set("Fix the build");
    frame.appendActivity(user);
    var reply: controller.ActivityItem = .{ .kind = .assistant, .sequence = 2 };
    reply.body.set("Opened a codex chat for it.");
    frame.appendActivity(reply);
    state.companion_controller.setFrame(frame);
    const geometry = computeGeometry(&state, 1360.0, 860.0);
    const conversation = geometry.conversation;

    // The point under the start of the reply's first line is offset 0 there.
    const top = conversationItemTop(&state, conversation, 1);
    const layout = itemTextLayout(&state, &state.companion_controller.presentation.activity[1], conversation, top);
    try std.testing.expectEqualStrings("Opened a codex chat for it.", layout.text);
    const first = layout.lines[0];
    const start = conversationPointAt(&state, conversation, first.x - 4.0, first.y + first.h * 0.5).?;
    try std.testing.expectEqual(controller.TextPoint{ .item = 1, .offset = 0 }, start);

    selectWordAt(&state, conversation, .{ .item = 1, .offset = 10 });
    var copied = (try selectedTextAlloc(&state, allocator, conversation)).?;
    try std.testing.expectEqualStrings("codex", copied);
    allocator.free(copied);

    selectItemAt(&state, conversation, 0);
    copied = (try selectedTextAlloc(&state, allocator, conversation)).?;
    try std.testing.expectEqualStrings("Fix the build", copied);
    allocator.free(copied);

    // Drag from inside the user message into the reply joins with a blank line.
    state.companion_controller.beginTextSelection(.{ .item = 0, .offset = 8 });
    state.companion_controller.extendTextSelection(.{ .item = 1, .offset = 6 });
    copied = (try selectedTextAlloc(&state, allocator, conversation)).?;
    try std.testing.expectEqualStrings("build\n\nOpened", copied);
    allocator.free(copied);

    selectAllConversation(&state, conversation);
    render(&state, 1360.0, 860.0);
    copied = (try selectedTextAlloc(&state, allocator, conversation)).?;
    defer allocator.free(copied);
    try std.testing.expectEqualStrings("Fix the build\n\nOpened a codex chat for it.", copied);

    // Right-click opens Copy / Select all above a dismiss layer.
    state.companion_controller.openTextMenu(400.0, 300.0);
    registerHits(&state, geometry);
    const menu = textMenuLayout(&state, geometry);
    try std.testing.expectEqual(controller.HitAction.text_copy, state.companion_controller.hitAt(menu.rows[0].x + 4.0, menu.rows[0].y + 4.0).?);
    try std.testing.expectEqual(controller.HitAction.text_select_all, state.companion_controller.hitAt(menu.rows[1].x + 4.0, menu.rows[1].y + 4.0).?);
    try std.testing.expectEqual(controller.HitAction.menu_dismiss, state.companion_controller.hitAt(5.0, 5.0).?);
}

test "cursor is an I-beam over text and the composer and a pointer over controls" {
    const allocator = std.testing.allocator;
    theme.applyTheme(1.0);
    var state: runtime.AppState = undefined;
    try testState(allocator, &state);
    defer deinitTestState(allocator, &state);
    state.companion_controller.show();
    state.companion_controller.settleTransition();
    state.companion_controller.frame_width = 1360.0;
    state.companion_controller.frame_height = 860.0;
    var frame: controller.Frame = .{ .has_thread = true };
    _ = frame.setOwner("companion-ui", "chat-1");
    var reply: controller.ActivityItem = .{ .kind = .assistant, .sequence = 1 };
    reply.body.set("Opened a codex chat for it.");
    frame.appendActivity(reply);
    state.companion_controller.setFrame(frame);
    const geometry = computeGeometry(&state, 1360.0, 860.0);
    registerHits(&state, geometry);

    const top = conversationItemTop(&state, geometry.conversation, 0);
    const line = itemTextLayout(&state, &state.companion_controller.presentation.activity[0], geometry.conversation, top).lines[0];
    try std.testing.expectEqual(palette.platform.CursorShape.text, systemCursorAt(&state, line.x + 4.0, line.y + line.h * 0.5).?);
    // Blank conversation space below the text keeps the arrow.
    try std.testing.expectEqual(palette.platform.CursorShape.default, systemCursorAt(&state, line.x + 4.0, geometry.conversation.y + geometry.conversation.h - 4.0).?);
    const composer = composerRect(geometry.footer);
    state.syncCompanionComposer(composer);
    const text_area = state.companion_composer.textRect();
    try std.testing.expectEqual(palette.platform.CursorShape.text, systemCursorAt(&state, text_area.x + 8.0, text_area.y + 8.0).?);
    const model = state.companion_composer.modelRect();
    try std.testing.expectEqual(palette.platform.CursorShape.pointer, systemCursorAt(&state, model.x + model.w * 0.5, model.y + model.h * 0.5).?);
    const send = state.companion_composer.sendButtonRect();
    state.companion_composer.send_state = .send;
    try std.testing.expectEqual(palette.platform.CursorShape.pointer, systemCursorAt(&state, send.x + send.w * 0.5, send.y + send.h * 0.5).?);
    try std.testing.expectEqual(palette.platform.CursorShape.pointer, systemCursorAt(&state, geometry.close_button.x + 4.0, geometry.close_button.y + 4.0).?);
    try std.testing.expectEqual(palette.platform.CursorShape.pointer, systemCursorAt(&state, geometry.name_button.x + 4.0, geometry.name_button.y + 4.0).?);
    try std.testing.expect(systemCursorAt(&state, 5.0, 5.0) == null);
}

test "header plus starts a new conversation and every header control has a tooltip" {
    const allocator = std.testing.allocator;
    theme.applyTheme(1.0);
    var state: runtime.AppState = undefined;
    try testState(allocator, &state);
    defer deinitTestState(allocator, &state);
    state.companion_controller.show();
    state.companion_controller.settleTransition();
    const geometry = computeGeometry(&state, 1360.0, 860.0);
    registerHits(&state, geometry);
    try std.testing.expectEqual(controller.HitAction.menu_new_conversation, state.companion_controller.hitAt(geometry.new_button.x + 4.0, geometry.new_button.y + 4.0).?);

    const cases = .{
        .{ geometry.new_button, "New conversation with Juniper" },
        .{ geometry.close_button, "Minimize" },
        .{ geometry.name_button, "Switch companion, edit Juniper, rename, standing orders" },
    };
    inline for (cases) |case| {
        state.palette_overlay_batch.clear();
        state.transcript_controller.palette_mouse_x = case[0].x + 4.0;
        state.transcript_controller.palette_mouse_y = case[0].y + 4.0;
        render(&state, 1360.0, 860.0);
        try std.testing.expect(batchHasText(&state.palette_overlay_batch, case[1]));
        try expectBatchInsideWindow(&state.palette_overlay_batch, .{ .w = 1360.0, .h = 860.0 });
    }
}

const TEST_MINUTE_MS: i64 = std.time.ms_per_min;

/// Three schedules: an enabled weekday one, a paused failing one, and a
/// one-off; times are relative to `now_ms`.
fn setTestSchedules(state: *runtime.AppState, now_ms: i64) void {
    var rows: [3]controller.ScheduleRow = .{ .{ .enabled = true }, .{ .enabled = false }, .{ .enabled = true } };
    _ = rows[0].id.set("sch-1");
    rows[0].name.set("Morning CI check");
    rows[0].prompt.set("Check CI for every workspace and tell me what failed.");
    rows[0].repeat = .{ .daily = .{ .hour = 9, .minute = 0, .weekdays = 0b0111110 } };
    rows[0].next_run_ms = now_ms + 190 * TEST_MINUTE_MS;
    rows[0].last_run_ms = now_ms - 125 * TEST_MINUTE_MS;
    rows[0].last_status = .ok;
    _ = rows[1].id.set("sch-2");
    rows[1].name.set("Deploy ping");
    rows[1].prompt.set("Ping the staging deploy.");
    rows[1].repeat = .{ .interval = 120 };
    rows[1].last_status = .failed;
    rows[1].last_error.set("provider offline");
    _ = rows[2].id.set("sch-3");
    rows[2].name.set("Release notes");
    rows[2].prompt.set("Draft the release notes.");
    rows[2].repeat = .{ .once = .{ .at_ms = now_ms, .local = .{ .month = 10, .day = 20, .weekday = 2, .hour = 14, .minute = 30 }, .this_week = true } };
    rows[2].next_run_ms = now_ms + 20 * TEST_MINUTE_MS;
    for (&rows) |*row| {
        var buffer: [96]u8 = undefined;
        row.repeat_text.set(controller.formatScheduleRepeat(&buffer, row.repeat));
    }
    state.companion_controller.setSchedules(&rows, rows.len);
}

fn openTestSchedulesView(state: *runtime.AppState, width: f32, height: f32) void {
    state.companion_controller.show();
    state.companion_controller.settleTransition();
    state.companion_controller.frame_width = width;
    state.companion_controller.frame_height = height;
    state.companion_controller.setView(.schedules);
}

test "schedules view replaces the conversation and stays inside the window across sizes and scales" {
    const allocator = std.testing.allocator;
    defer theme.applyTheme(1.0);
    inline for (.{
        .{ @as(f32, 1360.0), @as(f32, 860.0), @as(f32, 1.0) },
        .{ @as(f32, 900.0), @as(f32, 700.0), @as(f32, 1.25) },
        .{ @as(f32, 390.0), @as(f32, 760.0), @as(f32, 1.0) },
        .{ @as(f32, 1280.0), @as(f32, 420.0), @as(f32, 1.5) },
        .{ @as(f32, 2536.0), @as(f32, 1030.0), @as(f32, 1.5) },
    }) |fixture| {
        theme.applyTheme(fixture[2]);
        var state: runtime.AppState = undefined;
        try testState(allocator, &state);
        defer deinitTestState(allocator, &state);
        const window: palette.Rect = .{ .w = fixture[0], .h = fixture[1] };
        setTestSchedules(&state, platform_runtime.unixTimestampMs());
        openTestSchedulesView(&state, fixture[0], fixture[1]);
        _ = state.companion_controller.handleScheduleAction(.schedule_expand, 0);
        _ = state.companion_controller.handleScheduleAction(.schedule_delete, 2);

        render(&state, fixture[0], fixture[1]);
        try expectBatchInsideWindow(&state.palette_overlay_batch, window);
        try std.testing.expect(!batchHasText(&state.palette_overlay_batch, "Hi, I'm Juniper."));
        try std.testing.expect(batchHasText(&state.palette_overlay_batch, "SCHEDULED TASKS · 3"));

        const geometry = computeGeometry(&state, fixture[0], fixture[1]);
        try std.testing.expectEqual(@as(f32, 0.0), geometry.conversation.h);
        try std.testing.expect(geometry.schedules.y >= geometry.header.y + geometry.header.h);
        try std.testing.expect(geometry.schedules.y + geometry.schedules.h <= geometry.footer.y + 0.5);
        try std.testing.expect(rectInside(geometry.schedules_button, geometry.header));
        const layout = schedulesLayout(&state, geometry);
        try std.testing.expectEqual(@as(usize, 3), layout.row_count);
        for (layout.rows[0..layout.row_count], 0..) |row, index| {
            try std.testing.expect(row.text_w > 0.0);
            const controls = if (index == 2) [_]palette.Rect{ row.confirm_label, row.confirm_no, row.confirm_yes } else [_]palette.Rect{ row.toggle, row.run, row.delete };
            for (controls) |control| {
                try std.testing.expect(control.x >= row.text_x + row.text_w);
                try std.testing.expect(control.x + control.w <= row.card.x + row.card.w);
            }
        }
    }
}

test "schedule rows show repeat, next run, and last result" {
    const allocator = std.testing.allocator;
    theme.applyTheme(1.0);
    var state: runtime.AppState = undefined;
    try testState(allocator, &state);
    defer deinitTestState(allocator, &state);
    setTestSchedules(&state, platform_runtime.unixTimestampMs());
    openTestSchedulesView(&state, 1360.0, 860.0);
    render(&state, 1360.0, 860.0);
    const batch = &state.palette_overlay_batch;
    try std.testing.expect(batchHasText(batch, "Morning CI check"));
    try std.testing.expect(batchHasText(batch, "Weekdays at 09:00 · Next: in 3h"));
    try std.testing.expect(batchHasText(batch, "Last run ok · 2h ago"));
    try std.testing.expect(batchHasText(batch, "Every 2 hours · Paused"));
    try std.testing.expect(batchHasText(batch, "Last run failed"));
    try std.testing.expect(batchHasText(batch, "Once · Tue 14:30 · Next: in 20m"));
    try std.testing.expect(batchHasText(batch, "Never run"));
    try std.testing.expect(batchHasText(batch, "Run"));
    try std.testing.expect(batchHasText(batch, "Back to chat"));
    // Two enabled schedules badge the header clock.
    try std.testing.expectEqualStrings("2", scheduleBadgeLabel(&state).?);
}

test "schedule hits route toggle, run, delete, and the inline confirm" {
    const allocator = std.testing.allocator;
    theme.applyTheme(1.0);
    var state: runtime.AppState = undefined;
    try testState(allocator, &state);
    defer deinitTestState(allocator, &state);
    setTestSchedules(&state, platform_runtime.unixTimestampMs());
    openTestSchedulesView(&state, 1360.0, 860.0);
    const companion = &state.companion_controller;
    var geometry = computeGeometry(&state, 1360.0, 860.0);
    registerHits(&state, geometry);
    var layout = schedulesLayout(&state, geometry);

    const Case = struct { rect: palette.Rect, action: controller.HitAction };
    const row = layout.rows[1];
    for ([_]Case{
        .{ .rect = row.toggle, .action = .schedule_toggle },
        .{ .rect = row.run, .action = .schedule_run },
        .{ .rect = row.delete, .action = .schedule_delete },
        .{ .rect = .{ .x = row.text_x, .y = row.head.y + 4.0, .w = 10.0, .h = 10.0 }, .action = .schedule_expand },
        .{ .rect = layout.back, .action = .schedules_view },
        .{ .rect = geometry.schedules_button, .action = .schedules_view },
    }) |case| {
        const x = case.rect.x + case.rect.w * 0.5;
        const y = case.rect.y + case.rect.h * 0.5;
        const hit = companion.hitEntryAt(x, y).?;
        try std.testing.expectEqual(case.action, hit.action);
        if (case.action != .schedules_view) try std.testing.expectEqual(@as(usize, 1), hit.index);
        try std.testing.expectEqual(palette.platform.CursorShape.pointer, systemCursorAt(&state, x, y).?);
    }
    // Blank list space is plain chrome.
    try std.testing.expectEqual(palette.platform.CursorShape.default, systemCursorAt(&state, geometry.schedules.x + 4.0, geometry.schedules.y + geometry.schedules.h - 4.0).?);

    // × asks "Delete?"; the row's controls become No / Yes.
    const press = companion.handlePointerButton(row.delete.x + 4.0, row.delete.y + 4.0, 1, true);
    try std.testing.expect(companion.handleScheduleAction(press.action.?, press.index) == null);
    _ = companion.handlePointerButton(row.delete.x + 4.0, row.delete.y + 4.0, 1, false);
    try std.testing.expect(companion.scheduleConfirming(1));
    registerHits(&state, geometry);
    layout = schedulesLayout(&state, geometry);
    const confirming = layout.rows[1];
    try std.testing.expectEqual(controller.HitAction.schedule_delete_confirm, companion.hitAt(confirming.confirm_yes.x + 4.0, confirming.confirm_yes.y + 4.0).?);
    try std.testing.expectEqual(controller.HitAction.schedule_delete_cancel, companion.hitAt(confirming.confirm_no.x + 4.0, confirming.confirm_no.y + 4.0).?);
    // The toggle under "Delete?" no longer routes to the switch.
    try std.testing.expect(companion.hitAt(confirming.toggle.x + 2.0, confirming.toggle.y + 2.0).? != .schedule_toggle);
    state.palette_overlay_batch.clear();
    render(&state, 1360.0, 860.0);
    try std.testing.expect(batchHasText(&state.palette_overlay_batch, "Delete?"));
    try std.testing.expect(batchHasText(&state.palette_overlay_batch, "Yes"));
    const yes = companion.hitEntryAt(confirming.confirm_yes.x + 4.0, confirming.confirm_yes.y + 4.0).?;
    const intent = companion.handleScheduleAction(yes.action, yes.index).?;
    try std.testing.expectEqualStrings("sch-2", intent.delete.slice());
    try std.testing.expect(companion.schedulePending(1));

    // The icon controls explain themselves on hover.
    geometry = computeGeometry(&state, 1360.0, 860.0);
    layout = schedulesLayout(&state, geometry);
    const hovered = layout.rows[0].delete;
    state.palette_overlay_batch.clear();
    state.transcript_controller.palette_mouse_x = hovered.x + 4.0;
    state.transcript_controller.palette_mouse_y = hovered.y + 4.0;
    render(&state, 1360.0, 860.0);
    try std.testing.expect(batchHasText(&state.palette_overlay_batch, "Delete"));
    try expectBatchInsideWindow(&state.palette_overlay_batch, .{ .w = 1360.0, .h = 860.0 });
}

test "header clock toggles the schedules view with a tooltip and an enabled-count badge" {
    const allocator = std.testing.allocator;
    theme.applyTheme(1.0);
    var state: runtime.AppState = undefined;
    try testState(allocator, &state);
    defer deinitTestState(allocator, &state);
    state.companion_controller.show();
    state.companion_controller.settleTransition();
    try std.testing.expect(scheduleBadgeLabel(&state) == null);
    const geometry = computeGeometry(&state, 1360.0, 860.0);
    registerHits(&state, geometry);
    try std.testing.expectEqual(controller.HitAction.schedules_view, state.companion_controller.hitAt(geometry.schedules_button.x + 4.0, geometry.schedules_button.y + 4.0).?);
    state.transcript_controller.palette_mouse_x = geometry.schedules_button.x + 4.0;
    state.transcript_controller.palette_mouse_y = geometry.schedules_button.y + 4.0;
    render(&state, 1360.0, 860.0);
    try std.testing.expect(batchHasText(&state.palette_overlay_batch, "Scheduled tasks"));

    setTestSchedules(&state, platform_runtime.unixTimestampMs());
    try std.testing.expectEqualStrings("2", scheduleBadgeLabel(&state).?);
    state.companion_controller.toggleSchedulesView();
    state.palette_overlay_batch.clear();
    render(&state, 1360.0, 860.0);
    try std.testing.expect(batchHasText(&state.palette_overlay_batch, "Back to conversation"));
    try expectBatchInsideWindow(&state.palette_overlay_batch, .{ .w = 1360.0, .h = 860.0 });
}

test "schedules view explains loading, failure, and the empty state with a composer example" {
    const allocator = std.testing.allocator;
    theme.applyTheme(1.0);
    var state: runtime.AppState = undefined;
    try testState(allocator, &state);
    defer deinitTestState(allocator, &state);
    openTestSchedulesView(&state, 1360.0, 860.0);
    render(&state, 1360.0, 860.0);
    try std.testing.expect(batchHasText(&state.palette_overlay_batch, "Loading scheduled tasks…"));

    state.companion_controller.setSchedules(&.{}, 0);
    state.palette_overlay_batch.clear();
    render(&state, 1360.0, 860.0);
    try std.testing.expect(batchHasText(&state.palette_overlay_batch, "No scheduled tasks yet"));
    try std.testing.expect(batchHasText(&state.palette_overlay_batch, "Ask Juniper to schedule something"));
    try std.testing.expect(batchHasText(&state.palette_overlay_batch, "Every weekday at 9:00, check CI"));
    try expectBatchInsideWindow(&state.palette_overlay_batch, .{ .w = 1360.0, .h = 860.0 });
    const geometry = computeGeometry(&state, 1360.0, 860.0);
    registerHits(&state, geometry);
    const empty = schedulesEmptyLayout(&state, schedulesLayout(&state, geometry).list);
    const x = empty.card.x + empty.card.w * 0.5;
    const y = empty.card.y + empty.card.h * 0.5;
    try std.testing.expectEqual(controller.HitAction.schedule_suggestion, state.companion_controller.hitAt(x, y).?);
    try std.testing.expectEqual(palette.platform.CursorShape.pointer, systemCursorAt(&state, x, y).?);
    // The composer stays put below the view so a request can be typed.
    const composer = composerRect(geometry.footer);
    try std.testing.expect(composer.w > 0.0 and composer.y >= geometry.schedules.y + geometry.schedules.h);

    state.companion_controller.setSchedulesError("Scheduled tasks need a newer Verde daemon. Relaunch Verde to use them.");
    state.palette_overlay_batch.clear();
    render(&state, 1360.0, 860.0);
    try std.testing.expect(batchHasText(&state.palette_overlay_batch, "Scheduled tasks need a newer Verde daemon."));
    try std.testing.expect(!batchHasText(&state.palette_overlay_batch, "No scheduled tasks yet"));
}

test "expanded schedule detail selects and copies its name and prompt" {
    const allocator = std.testing.allocator;
    theme.applyTheme(1.0);
    var state: runtime.AppState = undefined;
    try testState(allocator, &state);
    defer deinitTestState(allocator, &state);
    setTestSchedules(&state, platform_runtime.unixTimestampMs());
    openTestSchedulesView(&state, 1360.0, 860.0);
    const companion = &state.companion_controller;
    _ = companion.handleScheduleAction(.schedule_expand, 1);
    const geometry = computeGeometry(&state, 1360.0, 860.0);
    registerHits(&state, geometry);
    render(&state, 1360.0, 860.0);
    try std.testing.expect(batchHasText(&state.palette_overlay_batch, "PROMPT"));
    try std.testing.expect(batchHasText(&state.palette_overlay_batch, "Ping the staging deploy."));
    try std.testing.expect(batchHasText(&state.palette_overlay_batch, "provider offline"));

    const blocks = expandedScheduleBlocks(&state);
    try std.testing.expectEqual(@as(?usize, 1), blocks.row);
    try std.testing.expectEqual(@as(usize, 3), blocks.count);
    const found = expandedDetailLayout(&state, geometry, &blocks).?;
    const prompt_line = found.detail.blocks[1].lines[0];
    // The prompt is selectable text: an I-beam, and a point at its start.
    try std.testing.expectEqual(palette.platform.CursorShape.text, systemCursorAt(&state, prompt_line.x + 4.0, prompt_line.y + prompt_line.h * 0.5).?);
    try std.testing.expectEqual(controller.TextPoint{ .item = 1, .offset = 0 }, schedulePointAt(&state, geometry, prompt_line.x - 2.0, prompt_line.y + prompt_line.h * 0.5).?);
    try std.testing.expect(pointInRect(textArea(&state, geometry), prompt_line.x + 4.0, prompt_line.y + 2.0));

    selectWordAt(&state, geometry.conversation, .{ .item = 1, .offset = 10 });
    var copied = (try selectedTextAlloc(&state, allocator, geometry.conversation)).?;
    try std.testing.expectEqualStrings("staging", copied);
    allocator.free(copied);
    selectItemAt(&state, geometry.conversation, 1);
    copied = (try selectedTextAlloc(&state, allocator, geometry.conversation)).?;
    try std.testing.expectEqualStrings("Ping the staging deploy.", copied);
    allocator.free(copied);
    selectAllConversation(&state, geometry.conversation);
    copied = (try selectedTextAlloc(&state, allocator, geometry.conversation)).?;
    defer allocator.free(copied);
    try std.testing.expectEqualStrings("Deploy ping\n\nPing the staging deploy.\n\nprovider offline", copied);
    state.palette_overlay_batch.clear();
    render(&state, 1360.0, 860.0);
    try expectBatchInsideWindow(&state.palette_overlay_batch, .{ .w = 1360.0, .h = 860.0 });

    // Switching back to the conversation drops the detail selection.
    companion.toggleSchedulesView();
    try std.testing.expect(companion.textRange() == null);
}

test "expand covers the workspace beside the sidebar with a capped reading column" {
    const allocator = std.testing.allocator;
    theme.applyTheme(1.0);
    var state: runtime.AppState = undefined;
    try testState(allocator, &state);
    defer deinitTestState(allocator, &state);
    state.companion_controller.show();
    state.companion_controller.settleTransition();
    var frame: controller.Frame = .{ .has_thread = true };
    _ = frame.setOwner("companion-ui", "chat-1");
    var reply: controller.ActivityItem = .{ .kind = .assistant, .sequence = 1 };
    reply.body.set("Opened a codex chat for it.");
    frame.appendActivity(reply);
    state.companion_controller.setFrame(frame);

    const window: palette.Rect = .{ .w = 2400.0, .h = 900.0 };
    var geometry = computeGeometry(&state, window.w, window.h);
    try std.testing.expectApproxEqAbs(PANEL_WIDTH, geometry.panel.w, 0.01);
    registerHits(&state, geometry);
    try std.testing.expectEqual(controller.HitAction.toggle_expand, state.companion_controller.hitAt(geometry.expand_button.x + 4.0, geometry.expand_button.y + 4.0).?);

    // A chat composer under the floating panel: the panel stops above it so
    // its send button and footer chips stay uncovered.
    state.composer_controller.toolbar_overlay_valid = true;
    state.composer_controller.input_bounds_valid = true;
    state.composer_controller.input_min = .{ 1200.0, 640.0 };
    state.composer_controller.input_max = .{ 2200.0, 840.0 };
    state.composer_controller.toolbar_directory_rect = .{};
    state.composer_controller.toolbar_runtime_rect = .{};
    geometry = computeGeometry(&state, window.w, window.h);
    try std.testing.expectApproxEqAbs(640.0 - COMPOSER_GUTTER * companionScale(), geometry.panel.y + geometry.panel.h, 0.01);
    try std.testing.expect(geometry.footer.y + geometry.footer.h <= 640.0);
    // It also starts below the pane header row, leaving its actions clear.
    pane_header_bottom = 60.0;
    defer pane_header_bottom = 0.0;
    geometry = computeGeometry(&state, window.w, window.h);
    try std.testing.expectApproxEqAbs(60.0 + PANEL_HEADER_GAP * companionScale(), geometry.panel.y, 0.01);
    try std.testing.expectApproxEqAbs(640.0 - COMPOSER_GUTTER * companionScale(), geometry.panel.y + geometry.panel.h, 0.01);

    // Given the pane area, the open panel docks as a flush column at its
    // right edge and the panes give up exactly its width.
    state.app_config.companion_enabled = true;
    pane_area = .{ .x = 300.0, .y = 40.0, .w = 1800.0, .h = 860.0 };
    geometry = computeGeometry(&state, window.w, window.h);
    try std.testing.expect(geometry.docked);
    try std.testing.expectApproxEqAbs(paneReserve(&state, pane_area), geometry.panel.w, 0.01);
    try std.testing.expectApproxEqAbs(pane_area.x + pane_area.w, geometry.panel.x + geometry.panel.w, 0.01);
    try std.testing.expectApproxEqAbs(pane_area.y, geometry.panel.y, 0.01);
    try std.testing.expectApproxEqAbs(pane_area.h, geometry.panel.h, 0.01);
    // Too narrow for panes beside it: back to the floating panel.
    const narrow: palette.Rect = .{ .x = 300.0, .y = 40.0, .w = 600.0, .h = 860.0 };
    try std.testing.expectEqual(@as(f32, 0.0), paneReserve(&state, narrow));
    pane_area = .{};

    state.companion_controller.workspace_left = 300.0;
    state.companion_controller.expanded = true;
    geometry = computeGeometry(&state, window.w, window.h);
    // Edge to edge over the workspace area, like a maximized pane.
    try std.testing.expectApproxEqAbs(@as(f32, 300.0), geometry.panel.x, 0.01);
    try std.testing.expectApproxEqAbs(window.w, geometry.panel.x + geometry.panel.w, 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), geometry.panel.y, 0.01);
    try std.testing.expectApproxEqAbs(window.h, geometry.panel.h, 0.01);
    // The text column is capped like the chat transcript and centered.
    const widths = conversationWidths(geometry.conversation);
    try std.testing.expectApproxEqAbs(theme.scaledUi(READING_MAX_CSS), widths.text, 0.01);
    const left = columnX(geometry.conversation) - geometry.conversation.x;
    const right = geometry.conversation.x + geometry.conversation.w - (columnX(geometry.conversation) + widths.text);
    try std.testing.expectApproxEqAbs(left, right, 0.5);

    // Conversation text uses the chat transcript face and size.
    const layout = itemTextLayout(&state, &state.companion_controller.presentation.activity[0], geometry.conversation, conversationItemTop(&state, geometry.conversation, 0));
    try std.testing.expectEqual(palette.FontRole.prose, layout.lines[0].role);
    try std.testing.expectApproxEqAbs(theme.scaledUi(TRANSCRIPT_FONT_CSS), layout.lines[0].font, 0.01);

    render(&state, window.w, window.h);
    try expectBatchInsideWindow(&state.palette_overlay_batch, window);
}

/// Five crew rows: one needing approval, one running, three done.
fn setTestCrew(state: *runtime.AppState) void {
    const titles = [_][]const u8{ "Ship docs", "Fix login", "Bump deps", "Tidy CSS", "Rename API" };
    const attentions = [_]controller.Attention{ .done, .running, .done, .approval, .done };
    var rows: [titles.len]controller.ChatRow = undefined;
    for (&rows, titles, attentions, 0..) |*row, title, attention, index| {
        row.* = .{ .attention = attention };
        var buffer: [16]u8 = undefined;
        _ = row.workspace_id.set("companion-ui");
        _ = row.thread_id.set(std.fmt.bufPrint(&buffer, "chat-{d}", .{index}) catch unreachable);
        row.title.set(title);
        row.provider.set("codex");
        row.detail.set("Ran the suite; two snapshots changed.");
    }
    state.companion_controller.setCrew(&rows);
}

fn openTestPanel(state: *runtime.AppState, width: f32, height: f32) void {
    state.companion_controller.show();
    state.companion_controller.settleTransition();
    state.companion_controller.frame_width = width;
    state.companion_controller.frame_height = height;
}

test "a crew chat on another machine opens there or says why it cannot; local rows are unchanged" {
    const crew_store = @import("../state/composer_mentions.zig");
    const transcript = @import("companion_transcript.zig");
    const RuntimeService = @import("../runtime/service.zig");
    const allocator = std.testing.allocator;
    var state: runtime.AppState = undefined;
    try testState(allocator, &state);
    defer deinitTestState(allocator, &state);
    state.sidebar_notice_storage = std.mem.zeroes([256:0]u8);
    defer state.linked_chats.deinit(allocator);
    crew_store.reset();
    defer crew_store.reset();
    state.companion_roster.local_runtime_id.set("rt-local");
    const sync = &state.remote_companion_sync;
    const runtimes = [_][]const u8{ "rt-rich", "rt-mac" };
    for (runtimes, [_][]const u8{ "prof-rich", "prof-mac" }, [_][]const u8{ "Richetech", "Mac" }, 0..) |runtime_id, profile_id, label, index| {
        sync.trackers[index].runtime_id.set(runtime_id);
        sync.trackers[index].profile_id.set(profile_id);
        sync.trackers[index].label.set(label);
        sync.trackers[index].was_ready = index == 0;
    }
    sync.tracker_count = runtimes.len;

    // Same workspace id on every machine: ids alone would find the local chat.
    const thread_id = state.project_controller.projects.items[0].threads.items[0].local_thread_id;
    const hosts = [_][2][]const u8{ .{ "", "" }, .{ "rt-rich", "Richetech" }, .{ "rt-mac", "Mac" }, .{ "rt-zod", "Zod" } };
    var rows: [hosts.len]controller.ChatRow = undefined;
    for (&rows, hosts) |*row, host| {
        row.* = .{ .attention = .running };
        _ = row.workspace_id.set("companion-ui");
        _ = row.thread_id.set(thread_id);
        row.title.set("Fix CI");
        row.host_runtime_id.set(host[0]);
        row.host_label.set(host[1]);
        // The Crew tab captions a remote group with its machine.
        try std.testing.expectEqualStrings(if (host[1].len > 0) host[1] else "Companion UI", crewPlaceLabel(&state, row));
        try std.testing.expect(samePlace(row, row) and (row == &rows[0] or !samePlace(row, &rows[0])));
    }
    state.companion_controller.setCrew(&rows);

    state.openCompanionChatRow(false, 3);
    try std.testing.expectEqualStrings("Zod isn't paired with this device.", state.sidebarNotice());
    state.openCompanionChatRow(false, 2);
    try std.testing.expectEqualStrings("Mac is offline.", state.sidebarNotice());

    // Paired and online: the read goes to that machine's saved profile.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPath(std.testing.io, &path_buf);
    const profiles = try std.fs.path.join(allocator, &.{ path_buf[0..path_len], "profiles.json" });
    defer allocator.free(profiles);
    var service = try RuntimeService.init(allocator, std.testing.io, profiles, .{ .durable_credentials = false });
    defer service.deinit();
    state.runtime_service = &service;
    defer state.runtime_service = null;
    state.openCompanionChatRow(false, 1);
    const preview = &sync.remote_chat_preview;
    try std.testing.expectEqualStrings("prof-rich", preview.host_id.slice());
    try std.testing.expectEqualStrings("companion-ui", preview.workspace_id.slice());
    try std.testing.expectEqualStrings(thread_id, preview.thread_id.slice());
    // This fixture has no live connection behind the profile.
    try std.testing.expectEqualStrings("Could not reach Richetech to open that chat.", state.sidebarNotice());

    // Transcript crew cards and mention links take the same path.
    crew_store.applyCrewJson(allocator,
        \\{"crew":[{"companion_id":"cmp_j","workspace_id":"companion-ui","thread_id":"t1","title":"Fix CI","runtime_id":"rt-mac","host_label":"Mac"},
        \\{"companion_id":"cmp_j","workspace_id":"companion-ui","thread_id":"t2","title":"Docs","runtime_id":"91b7b4b9cce1f8487cb771563096f9fb","host_label":"Zod"}]}
    );
    try std.testing.expectEqualStrings("Fix CI", crew_store.crewEntries()[0].title.slice());
    transcript.activate(&state, .crew, 0);
    try std.testing.expectEqualStrings("Mac is offline.", state.sidebarNotice());
    try std.testing.expect(state.openMentionLink("chat:companion-ui/t2?host=91b7b4b9cce1f8487cb771563096f9fb"));
    try std.testing.expectEqualStrings("Zod isn't paired with this device.", state.sidebarNotice());

    // A row naming this machine, or none, is local.
    try std.testing.expect(!state.openRemoteChat("rt-local", "Here", "companion-ui", thread_id, "Fix CI"));
    try std.testing.expect(!state.openRemoteChat("", "", "companion-ui", thread_id, "Fix CI"));
}

test "crew collapses to a one-line summary and auto-opens on a new need" {
    const allocator = std.testing.allocator;
    defer theme.applyTheme(1.0);
    theme.applyTheme(1.25);
    var state: runtime.AppState = undefined;
    try testState(allocator, &state);
    defer deinitTestState(allocator, &state);
    openTestPanel(&state, 1360.0, 860.0);
    var rows: [3]controller.ChatRow = .{ .{ .attention = .running }, .{ .attention = .done }, .{ .attention = .done } };
    for (&rows, 0..) |*row, index| {
        _ = row.workspace_id.set("companion-ui");
        _ = row.thread_id.set(([_][]const u8{ "a", "b", "c" })[index]);
        row.title.set("Crew chat");
    }
    state.companion_controller.setCrew(&rows);

    // Collapsed: exactly the header line, with chevron and summary.
    var geometry = computeGeometry(&state, 1360.0, 860.0);
    try std.testing.expectApproxEqAbs(CREW_HEADER_HEIGHT * 1.25, geometry.crew.h, 0.01);
    try std.testing.expectEqualStrings("CREW · 3 — 1 running · 2 done", crewSummaryText(&state));
    render(&state, 1360.0, 860.0);
    try std.testing.expect(batchHasText(&state.palette_overlay_batch, "CREW · 3 — 1 running · 2 done"));
    try std.testing.expect(!batchHasText(&state.palette_overlay_batch, "Crew chat"));
    registerHits(&state, geometry);
    const header = crewHeaderRect(geometry.crew);
    try std.testing.expectEqual(palette.platform.CursorShape.pointer, systemCursorAt(&state, header.x + 6.0, header.y + 6.0).?);
    state.palette_overlay_batch.clear();
    state.transcript_controller.palette_mouse_x = header.x + 6.0;
    state.transcript_controller.palette_mouse_y = header.y + 6.0;
    render(&state, 1360.0, 860.0);
    try std.testing.expect(batchHasText(&state.palette_overlay_batch, "Show crew"));

    // A row starting to need approval opens the list on its own.
    rows[0].attention = .approval;
    state.companion_controller.setCrew(&rows);
    try std.testing.expect(state.companion_controller.crew_list_open);
    geometry = computeGeometry(&state, 1360.0, 860.0);
    try std.testing.expect(geometry.crew.h > CREW_HEADER_HEIGHT * 1.25);
    try std.testing.expectEqualStrings("CREW · 3 — 1 needs you · 2 done", crewSummaryText(&state));
    state.palette_overlay_batch.clear();
    render(&state, 1360.0, 860.0);
    try std.testing.expect(batchHasText(&state.palette_overlay_batch, "Hide crew"));
    try std.testing.expect(batchHasText(&state.palette_overlay_batch, "Crew chat"));

    // Collapsing by hand sticks while the same need persists.
    state.companion_controller.toggleCrewList();
    state.companion_controller.setCrew(&rows);
    geometry = computeGeometry(&state, 1360.0, 860.0);
    try std.testing.expectApproxEqAbs(CREW_HEADER_HEIGHT * 1.25, geometry.crew.h, 0.01);
}

test "open crew lists needs and running first, folds done rows, and routes clear done" {
    const allocator = std.testing.allocator;
    theme.applyTheme(1.0);
    var state: runtime.AppState = undefined;
    try testState(allocator, &state);
    defer deinitTestState(allocator, &state);
    openTestPanel(&state, 1360.0, 860.0);
    setTestCrew(&state);
    const companion = &state.companion_controller;
    // The approval row was a new need, so the list is already open.
    try std.testing.expect(companion.crew_list_open);
    var geometry = computeGeometry(&state, 1360.0, 860.0);
    registerHits(&state, geometry);

    const Expect = struct { action: controller.HitAction, title: ?[]const u8 };
    const expected = [_]Expect{
        .{ .action = .crew_open, .title = "Tidy CSS" },
        .{ .action = .crew_open, .title = "Fix login" },
        .{ .action = .crew_done_toggle, .title = null },
    };
    for (expected, 0..) |want, index| {
        const line = crewLineRect(geometry.crew, index);
        try std.testing.expect(crewLineFits(geometry.crew, line));
        const hit = companion.hitEntryAt(line.x + 4.0, line.y + 4.0).?;
        try std.testing.expectEqual(want.action, hit.action);
        if (want.title) |title| try std.testing.expectEqualStrings(title, companion.crew[hit.index].title.slice());
        try std.testing.expectEqual(palette.platform.CursorShape.pointer, systemCursorAt(&state, line.x + 4.0, line.y + 4.0).?);
    }
    try std.testing.expect(!crewLineFits(geometry.crew, crewLineRect(geometry.crew, 3)));

    // Rows are one line: title and provider, preview only as a tooltip.
    render(&state, 1360.0, 860.0);
    try std.testing.expect(batchHasText(&state.palette_overlay_batch, "3 done"));
    try std.testing.expect(batchHasText(&state.palette_overlay_batch, CREW_CLEAR_LABEL));
    try std.testing.expect(!batchHasText(&state.palette_overlay_batch, "Ran the suite"));
    try std.testing.expect(!batchHasText(&state.palette_overlay_batch, "Ship docs"));
    const first = crewLineRect(geometry.crew, 0);
    state.palette_overlay_batch.clear();
    state.transcript_controller.palette_mouse_x = first.x + 40.0;
    state.transcript_controller.palette_mouse_y = first.y + 6.0;
    render(&state, 1360.0, 860.0);
    try std.testing.expect(batchHasText(&state.palette_overlay_batch, "Ran the suite; two snapshots changed."));
    try expectBatchInsideWindow(&state.palette_overlay_batch, .{ .w = 1360.0, .h = 860.0 });

    // "Clear done" sits on the fold and wins over the fold's own toggle.
    const fold = crewLineRect(geometry.crew, 2);
    const clear = crewClearButton(fold);
    try std.testing.expect(rectInside(clear, fold));
    try std.testing.expectEqual(controller.HitAction.crew_clear_done, companion.hitAt(clear.x + clear.w * 0.5, clear.y + clear.h * 0.5).?);
    try std.testing.expectEqual(palette.platform.CursorShape.pointer, systemCursorAt(&state, clear.x + 4.0, clear.y + 4.0).?);
    state.palette_overlay_batch.clear();
    state.transcript_controller.palette_mouse_x = clear.x + 4.0;
    state.transcript_controller.palette_mouse_y = clear.y + 4.0;
    render(&state, 1360.0, 860.0);
    try std.testing.expect(batchHasText(&state.palette_overlay_batch, "Unlink finished chats from this conversation"));
    // Without an active companion thread the clear is a harmless no-op.
    state.clearCompanionCrewDone();

    // Unfolding lists the done rows after the fold.
    companion.toggleCrewDone();
    geometry = computeGeometry(&state, 1360.0, 860.0);
    registerHits(&state, geometry);
    for (3..6) |index| {
        const line = crewLineRect(geometry.crew, index);
        try std.testing.expect(crewLineFits(geometry.crew, line));
        const hit = companion.hitEntryAt(line.x + 4.0, line.y + 4.0).?;
        try std.testing.expectEqual(controller.HitAction.crew_open, hit.action);
        try std.testing.expectEqual(controller.Attention.done, companion.crew[hit.index].attention);
    }
    // Opening one from the list tidies it away behind "Show all".
    const opened = companion.hitEntryAt(crewLineRect(geometry.crew, 3).x + 4.0, crewLineRect(geometry.crew, 3).y + 4.0).?;
    companion.noteCrewOpened(opened.index);
    geometry = computeGeometry(&state, 1360.0, 860.0);
    registerHits(&state, geometry);
    const show_all = crewLineRect(geometry.crew, 5);
    try std.testing.expectEqual(controller.HitAction.crew_show_all, companion.hitAt(show_all.x + 4.0, show_all.y + 4.0).?);
    state.palette_overlay_batch.clear();
    render(&state, 1360.0, 860.0);
    try std.testing.expect(batchHasText(&state.palette_overlay_batch, "2 done"));
    try std.testing.expect(batchHasText(&state.palette_overlay_batch, "Show all · 1 older"));
    try std.testing.expect(geometry.conversation.y >= geometry.crew.y + geometry.crew.h);
}

test "full view puts needs-you, crew, and routines in a right panel inside the window across sizes and scales" {
    const allocator = std.testing.allocator;
    defer theme.applyTheme(1.0);
    inline for (.{
        .{ @as(f32, 2400.0), @as(f32, 900.0), @as(f32, 1.0), @as(f32, 300.0) },
        .{ @as(f32, 1600.0), @as(f32, 900.0), @as(f32, 1.25), @as(f32, 260.0) },
        .{ @as(f32, 1366.0), @as(f32, 768.0), @as(f32, 1.26), @as(f32, 240.0) },
        .{ @as(f32, 900.0), @as(f32, 700.0), @as(f32, 1.0), @as(f32, 280.0) },
        .{ @as(f32, 1280.0), @as(f32, 420.0), @as(f32, 1.5), @as(f32, 200.0) },
        .{ @as(f32, 2536.0), @as(f32, 1030.0), @as(f32, 1.5), @as(f32, 300.0) },
    }) |fixture| {
        theme.applyTheme(fixture[2]);
        var state: runtime.AppState = undefined;
        try testState(allocator, &state);
        defer deinitTestState(allocator, &state);
        // The opt-in scope pill must fit too (R3/R4).
        state.app_config.companion_header_details = true;
        const window: palette.Rect = .{ .w = fixture[0], .h = fixture[1] };
        openTestPanel(&state, window.w, window.h);
        var frame: controller.Frame = .{ .has_thread = true };
        _ = frame.setOwner("companion-ui", "chat-1");
        var reply: controller.ActivityItem = .{ .kind = .assistant, .sequence = 1 };
        reply.body.set("Opened a codex chat for it and it is running the build now.");
        frame.appendActivity(reply);
        state.companion_controller.setFrame(frame);
        setTestCrew(&state);
        state.companion_controller.workspace_left = fixture[3];
        state.companion_controller.expanded = true;

        const geometry = computeGeometry(&state, window.w, window.h);
        const s = fixture[2];
        try std.testing.expect(geometry.full);
        try std.testing.expect(geometry.scope_button.w > 0.0 and geometry.scope_button.x >= geometry.panel.x and geometry.scope_button.x + geometry.scope_button.w <= window.w + 0.5);
        if (geometry.right_panel.w > 0.0) {
            try std.testing.expectApproxEqAbs(RIGHT_PANEL_WIDTH * s, geometry.right_panel.w, 0.01);
            try std.testing.expect(rectFitsWindow(geometry.right_panel, window.w + 0.5, window.h + 0.5));
            try std.testing.expect(geometry.conversation.x + geometry.conversation.w <= geometry.right_panel.x + 0.5);
            const composer = composerRect(geometry.footer);
            try std.testing.expect(composer.x + composer.w <= geometry.right_panel.x + 0.5);
            try std.testing.expectApproxEqAbs(geometry.header.y + geometry.header.h + BODY_TOP_GAP * s, geometry.conversation.y, 0.01);
            for (geometry.tabs) |tab| try std.testing.expect(rectInside(tab, geometry.right_panel));
            // Crew moves into its tab, grouped by workspace.
            try std.testing.expectEqual(@as(f32, 0.0), geometry.crew.h);
            state.companion_controller.full_tab = .crew;
            registerHits(&state, geometry);
            try std.testing.expect(countHits(&state, .crew_open) > 0);
            try std.testing.expectEqual(FULL_TAB_COUNT, countHits(&state, .full_tab));
        } else {
            // Narrow: crew stacks above the conversation (when it fits at all).
            if (fixture[1] >= 700.0) try std.testing.expect(geometry.crew.h > 0.0);
            try std.testing.expect(geometry.conversation.y >= geometry.crew.y + geometry.crew.h);
        }
        state.palette_overlay_batch.clear();
        render(&state, window.w, window.h);
        try expectBatchInsideWindow(&state.palette_overlay_batch, window);
        try std.testing.expect(batchHasText(&state.palette_overlay_batch, "↔ All workspaces"));
        // Wide windows get the right panel; the narrow one stacks.
        if (fixture[0] >= 1600.0) try std.testing.expect(geometry.right_panel.w > 0.0);
        if (fixture[0] == 900.0) try std.testing.expectEqual(@as(f32, 0.0), geometry.right_panel.w);
    }
}

test "full view header: only ⋯ by default, scope and brain in its menu, scope pill opt-in" {
    const allocator = std.testing.allocator;
    theme.applyTheme(1.0);
    var state: runtime.AppState = undefined;
    try testState(allocator, &state);
    defer deinitTestState(allocator, &state);
    state.companion_roster.loaded = true;
    state.companion_roster.count = 1;
    state.companion_roster.entries[0] = .{ .lead = true };
    state.companion_roster.entries[0].name.set("Juniper");
    openTestPanel(&state, 2000.0, 900.0);
    state.companion_controller.expanded = true;
    var geometry = computeGeometry(&state, 2000.0, 900.0);
    registerHits(&state, geometry);
    // R3/R4: avatar, name and ★ only, plus "⋯"; no scope, brain or budget.
    try std.testing.expectEqual(@as(f32, 0.0), geometry.scope_button.w);
    try std.testing.expectEqual(@as(f32, 0.0), geometry.brain_button.w);
    try std.testing.expectEqual(@as(f32, 0.0), geometry.budget_meter.w);
    try std.testing.expectEqual(controller.HitAction.full_more, state.companion_controller.hitAt(geometry.more_button.x + 4.0, geometry.more_button.y + 4.0).?);
    render(&state, 2000.0, 900.0);
    try std.testing.expect(batchHasText(&state.palette_overlay_batch, "★ lead"));
    try std.testing.expect(batchHasText(&state.palette_overlay_batch, "Idle"));
    try std.testing.expect(!batchHasText(&state.palette_overlay_batch, "↔ All workspaces ▾"));

    state.companion_controller.openMenu(.more);
    geometry = computeGeometry(&state, 2000.0, 900.0);
    registerHits(&state, geometry);
    try std.testing.expectEqual(@as(usize, MORE_ACTIONS.len), state.companion_controller.sheet.stop_count);
    state.palette_overlay_batch.clear();
    render(&state, 2000.0, 900.0);
    try std.testing.expect(batchHasText(&state.palette_overlay_batch, "Works across: All workspaces…"));
    try std.testing.expect(batchHasText(&state.palette_overlay_batch, "New conversation"));
    try std.testing.expect(batchHasText(&state.palette_overlay_batch, "★ Lead companion"));
    // "Works across: …" opens the scope popover, anchored to "⋯".
    runMenuAction(&state, .full_scope, 0);
    try std.testing.expectEqual(controller.Menu.scope, state.companion_controller.menu);
    state.companion_controller.closeMenu();

    // "Show workspace scope in companion header" brings the pill back.
    state.app_config.companion_header_details = true;
    geometry = computeGeometry(&state, 2000.0, 900.0);
    registerHits(&state, geometry);
    try std.testing.expectEqual(controller.HitAction.full_scope, state.companion_controller.hitAt(geometry.scope_button.x + 4.0, geometry.scope_button.y + 4.0).?);
    try std.testing.expectEqual(@as(f32, 0.0), geometry.brain_button.w);

    state.companion_controller.openMenu(.scope);
    registerHits(&state, geometry);
    state.palette_overlay_batch.clear();
    render(&state, 2000.0, 900.0);
    try std.testing.expect(batchHasText(&state.palette_overlay_batch, "Include new workspaces automatically"));
    try std.testing.expect(batchHasText(&state.palette_overlay_batch, "Only selected…"));
}

test "companion composer rect lands on whole pixels at fractional scales" {
    const allocator = std.testing.allocator;
    defer theme.applyTheme(1.0);
    inline for (.{ @as(f32, 1.25), @as(f32, 1.26), @as(f32, 1.5) }) |scale| {
        theme.applyTheme(scale);
        var state: runtime.AppState = undefined;
        try testState(allocator, &state);
        defer deinitTestState(allocator, &state);
        openTestPanel(&state, 1365.0, 857.0);
        inline for (.{ false, true }) |expanded| {
            state.companion_controller.expanded = expanded;
            state.companion_controller.workspace_left = 233.3;
            const composer = composerRect(computeGeometry(&state, 1365.0, 857.0).footer);
            try std.testing.expect(composer.w > 0.0 and composer.h > 0.0);
            for ([_]f32{ composer.x, composer.y, composer.x + composer.w, composer.y + composer.h }) |edge| {
                try std.testing.expectEqual(@round(edge), edge);
            }
            // The frame the composer draws is exactly these snapped bounds.
            state.syncCompanionComposer(composer);
            const frame = state.companion_composer.frameRect();
            try std.testing.expectEqual(composer.x, frame.x);
            try std.testing.expectEqual(composer.y + composer.h, frame.y + frame.h);
        }
    }
}

test "companion conversation wraps once and re-wraps only when text, width, or size change" {
    const allocator = std.testing.allocator;
    theme.applyTheme(1.0);
    var state: runtime.AppState = undefined;
    try testState(allocator, &state);
    defer deinitTestState(allocator, &state);
    openTestPanel(&state, 1360.0, 860.0);
    var frame: controller.Frame = .{ .has_thread = true };
    _ = frame.setOwner("companion-ui", "chat-1");
    var user: controller.ActivityItem = .{ .kind = .user, .sequence = 1 };
    user.body.set("Fix the build and tell me what broke in the release branch");
    frame.appendActivity(user);
    var reply: controller.ActivityItem = .{ .kind = .assistant, .sequence = 2 };
    reply.body.set("I opened a **codex** chat in verde. It is running the build and will report back when it knows more about the failure.");
    frame.appendActivity(reply);
    state.companion_controller.setFrame(frame);
    const companion = &state.companion_controller;

    render(&state, 1360.0, 860.0);
    const misses = companion.wrap_cache_misses;
    try std.testing.expectEqual(@as(usize, 2), misses);
    // Repeated frames, hovers and hit tests reuse the wraps.
    for (0..3) |_| {
        state.palette_overlay_batch.clear();
        render(&state, 1360.0, 860.0);
        _ = systemCursorAt(&state, 700.0, 300.0);
    }
    try std.testing.expectEqual(misses, companion.wrap_cache_misses);
    // The cached layout matches a fresh measured wrap.
    const geometry = computeGeometry(&state, 1360.0, 860.0);
    const item = &companion.presentation.activity[1];
    const layout = itemTextLayout(&state, item, geometry.conversation, 0.0);
    const fresh = wrapText(conversationalText(&state, item.body.slice()), conversationWidths(geometry.conversation).text, .prose, bodyFont(), ASSISTANT_MAX_LINES);
    try std.testing.expectEqual(fresh.count, layout.count);
    for (fresh.lines[0..fresh.count], layout.lines[0..layout.count]) |want, got| try std.testing.expectEqualStrings(want, got.text);

    // A streamed reply that grows re-wraps just that item.
    companion.presentation.activity[1].body.set("I opened a **codex** chat in verde. It is running the build and will report back when it knows more about the failure. Done:");
    state.palette_overlay_batch.clear();
    render(&state, 1360.0, 860.0);
    try std.testing.expectEqual(misses + 1, companion.wrap_cache_misses);
    // A new width (expanded panel) or display scale re-wraps everything.
    companion.expanded = true;
    state.palette_overlay_batch.clear();
    render(&state, 1360.0, 860.0);
    try std.testing.expectEqual(misses + 3, companion.wrap_cache_misses);
    theme.applyTheme(1.25);
    defer theme.applyTheme(1.0);
    state.palette_overlay_batch.clear();
    render(&state, 1360.0, 860.0);
    try std.testing.expectEqual(misses + 5, companion.wrap_cache_misses);
}

test "edit sheet shows Shape only for Cubby, the color row, and the workspace checklist" {
    const allocator = std.testing.allocator;
    theme.applyTheme(1.0);
    var state: runtime.AppState = undefined;
    try testState(allocator, &state);
    defer deinitTestState(allocator, &state);
    state.companion_controller.show();
    state.companion_controller.settleTransition();
    state.companion_roster.loaded = true;
    state.companion_roster.count = 1;
    state.companion_roster.entries[0] = .{ .look = .leo, .scope = .selected };
    state.companion_roster.entries[0].name.set("Juniper");
    state.companion_roster.entries[0].scope_workspace_ids[0].set("companion-ui");
    state.companion_roster.entries[0].scope_workspace_count = 1;
    state.companion_controller.sheet.workspace_count = 1;
    state.companion_controller.sheet.workspaces[0].id.set("companion-ui");
    state.companion_controller.sheet.workspaces[0].label.set("Companion UI");
    state.companion_controller.openSheet(.edit, state.companion_roster.entries[0].appearance(), .steady);
    state.companion_controller.sheet.workspace_count = 1;
    state.companion_controller.sheet.workspaces[0].id.set("companion-ui");
    state.companion_controller.sheet.workspaces[0].label.set("Companion UI");
    const geometry = computeGeometry(&state, 1360.0, 860.0);

    // Leo: Look, Color, Works across; no Shape tab.
    registerHits(&state, geometry);
    try std.testing.expectEqual(@as(usize, 3), countHits(&state, .sheet_tab));
    render(&state, 1360.0, 860.0);
    try std.testing.expect(batchHasText(&state.palette_overlay_batch, "Works across"));
    try std.testing.expect(batchHasText(&state.palette_overlay_batch, "Shapes are only offered for the Cubby look."));

    // Cubby: the Shape tab appears and lists every shape.
    state.companion_controller.sheet.appearance.look = .cubby;
    state.companion_controller.sheet.tab = .shape;
    registerHits(&state, geometry);
    try std.testing.expectEqual(@as(usize, 4), countHits(&state, .sheet_tab));
    const shape_hits = countHits(&state, .sheet_shape);
    try std.testing.expect(shape_hits > 0 and shape_hits <= companion_roster.Shape.all.len);
    state.palette_overlay_batch.clear();
    render(&state, 1360.0, 860.0);
    try std.testing.expect(batchHasText(&state.palette_overlay_batch, "Pentagon"));

    // Color: Auto, Original, 12 swatches, and reset; Auto is labelled as following the theme.
    state.companion_controller.sheet.tab = .color;
    state.companion_controller.sheet.scroll_y = 0.0;
    registerHits(&state, geometry);
    try std.testing.expectEqual(COLOR_CHOICES, countHits(&state, .sheet_color));
    try std.testing.expectEqual(@as(usize, 1), countHits(&state, .sheet_color_reset));
    state.palette_overlay_batch.clear();
    render(&state, 1360.0, 860.0);
    try std.testing.expect(batchHasText(&state.palette_overlay_batch, "Auto · follows theme"));
    try std.testing.expect(batchHasText(&state.palette_overlay_batch, "Reset to default (Auto)"));
    state.app_config.companion_match_theme_colors = false;
    state.palette_overlay_batch.clear();
    render(&state, 1360.0, 860.0);
    try std.testing.expect(batchHasText(&state.palette_overlay_batch, "Auto · Original (theme matching off)"));

    // Works across: the two choices and one checkbox per workspace, each a stop.
    state.companion_controller.sheet.tab = .reach;
    registerHits(&state, geometry);
    const sheet = &state.companion_controller.sheet;
    var checkbox_stop = false;
    for (sheet.stops[0..sheet.stop_count]) |stop| {
        if (stop.action == .sheet_scope_workspace and stop.index == 0) checkbox_stop = true;
    }
    try std.testing.expect(checkbox_stop);
    state.palette_overlay_batch.clear();
    render(&state, 1360.0, 860.0);
    try std.testing.expect(batchHasText(&state.palette_overlay_batch, "All workspaces (new ones too)"));
    try std.testing.expect(batchHasText(&state.palette_overlay_batch, "Companion UI"));
    try expectBatchInsideWindow(&state.palette_overlay_batch, .{ .w = 1360.0, .h = 860.0 });
}

test "live call pill shows a failed call's reason with a dismiss, and the voice popover stays inside the window" {
    const allocator = std.testing.allocator;
    defer theme.applyTheme(1.0);
    inline for (.{
        .{ @as(f32, 1360.0), @as(f32, 860.0), @as(f32, 1.0) },
        .{ @as(f32, 900.0), @as(f32, 700.0), @as(f32, 1.25) },
        .{ @as(f32, 390.0), @as(f32, 760.0), @as(f32, 1.0) },
    }) |fixture| {
        theme.applyTheme(fixture[2]);
        var state: runtime.AppState = undefined;
        try testState(allocator, &state);
        defer deinitTestState(allocator, &state);
        const window: palette.Rect = .{ .w = fixture[0], .h = fixture[1] };
        state.companion_controller.show();
        state.companion_controller.settleTransition();
        state.live_voice.error_message = "The voice provider rejected the API key.";
        render(&state, fixture[0], fixture[1]);
        try expectBatchInsideWindow(&state.palette_overlay_batch, window);
        try std.testing.expect(batchHasText(&state.palette_overlay_batch, "rejected"));
        const geometry = computeGeometry(&state, fixture[0], fixture[1]);
        registerHits(&state, geometry);
        const pill = livePillLayout(&state, geometry).?;
        try std.testing.expect(rectFitsWindow(pill.pill, fixture[0], fixture[1]));
        try std.testing.expectEqual(controller.HitAction.live_end, state.companion_controller.hitAt(pill.end.x + pill.end.w * 0.5, pill.end.y + pill.end.h * 0.5).?);

        // The settings popover lists providers (no key = not choosable) and voices.
        const settings = &state.live_voice.settings;
        settings.loaded = true;
        settings.listing.count = 2;
        settings.listing.default_id.set("xai");
        settings.listing.providers[0] = .{ .configured = true };
        settings.listing.providers[0].id.set("xai");
        settings.listing.providers[0].label.set("xAI Grok Voice");
        settings.listing.providers[0].voice.set("eve");
        // Every xAI voice: far more than fit, so the list scrolls.
        for (0..30) |index| {
            var id_buffer: [16]u8 = undefined;
            var name_buffer: [16]u8 = undefined;
            const id = if (index == 0) "eve" else try std.fmt.bufPrint(&id_buffer, "v{d}", .{index});
            const name = if (index == 0) "Eve" else try std.fmt.bufPrint(&name_buffer, "Voice {d}", .{index});
            try std.testing.expect(settings.listing.providers[0].addVoice(id, name, "Female · multilingual"));
        }
        settings.listing.providers[1] = .{};
        settings.listing.providers[1].id.set("openai");
        settings.listing.providers[1].label.set("OpenAI Realtime");
        state.companion_controller.openMenu(.live_settings);
        state.palette_overlay_batch.clear();
        render(&state, fixture[0], fixture[1]);
        try expectBatchInsideWindow(&state.palette_overlay_batch, window);
        try std.testing.expect(batchHasText(&state.palette_overlay_batch, "No key"));
        try std.testing.expect(batchHasText(&state.palette_overlay_batch, "Voice 1"));
        try std.testing.expect(batchHasText(&state.palette_overlay_batch, "VOICE · 30"));
        if (fixture[0] > 400.0) try std.testing.expect(batchHasText(&state.palette_overlay_batch, "Female · multilingual"));
        registerHits(&state, geometry);
        const popover = liveSettingsLayout(&state, geometry).?;
        try std.testing.expect(rectFitsWindow(popover.menu, fixture[0], fixture[1]));
        try std.testing.expect(state.companion_controller.live_voice_max_scroll > 0.0);
        const voice = liveVoiceRowRect(&state, popover, 1);
        try std.testing.expectEqual(controller.HitAction.live_voice, state.companion_controller.hitAt(voice.x + 2.0, voice.y + 2.0).?);
        try std.testing.expectEqual(palette.platform.CursorShape.pointer, systemCursorAt(&state, voice.x + 2.0, voice.y + 2.0).?);
        const locked = popover.providers[1];
        try std.testing.expect(state.companion_controller.hitAt(locked.x + 4.0, locked.y + 4.0).? != .live_provider);

        // Keyboard: Shift+Tab wraps to the last voice and scrolls it into view.
        state.companion_controller.frame_width = fixture[0];
        state.companion_controller.frame_height = fixture[1];
        const shift_tab: palette.event.KeyEvent = .{ .key = .tab, .mod = .{ .shift = true } };
        try std.testing.expect(handleSheetKeyDown(&state, &shift_tab));
        try std.testing.expect(state.companion_controller.sheet.focusIs(.live_voice, 29));
        try std.testing.expectEqual(state.companion_controller.live_voice_max_scroll, state.companion_controller.live_voice_scroll_y);
        const last = liveVoiceRowRect(&state, liveSettingsLayout(&state, geometry).?, 29);
        try std.testing.expectEqual(controller.HitAction.live_voice, state.companion_controller.hitAt(last.x + 2.0, last.y + last.h * 0.5).?);
        const up: palette.event.KeyEvent = .{ .key = .up };
        try std.testing.expect(handleSheetKeyDown(&state, &up));
        try std.testing.expect(state.companion_controller.sheet.focusIs(.live_voice, 28));
        // The wheel scrolls the list back to the top.
        const list = liveSettingsLayout(&state, geometry).?.voice_list;
        try std.testing.expect(handleWheel(&state, list.x + 10.0, list.y + 10.0, 1000.0));
        try std.testing.expectEqual(@as(f32, 0.0), state.companion_controller.live_voice_scroll_y);
        state.companion_controller.closeMenu();
        state.live_voice.settings.deinit();
    }
}

test "live call pill sits by the bubble while the panel is collapsed" {
    const allocator = std.testing.allocator;
    theme.applyTheme(1.0);
    var state: runtime.AppState = undefined;
    try testState(allocator, &state);
    defer deinitTestState(allocator, &state);
    state.live_voice.error_message = "Couldn't reach the voice provider. Try again.";
    render(&state, 1360.0, 860.0);
    try expectBatchInsideWindow(&state.palette_overlay_batch, .{ .w = 1360.0, .h = 860.0 });
    try std.testing.expect(batchHasText(&state.palette_overlay_batch, "Couldn't reach"));
    const geometry = computeGeometry(&state, 1360.0, 860.0);
    registerHits(&state, geometry);
    const pill = livePillLayout(&state, geometry).?;
    try std.testing.expect(pill.pill.y + pill.pill.h <= geometry.dock.y);
    try std.testing.expectEqual(controller.HitAction.live_end, state.companion_controller.hitAt(pill.end.x + pill.end.w * 0.5, pill.end.y + pill.end.h * 0.5).?);
    try std.testing.expectEqual(controller.HitAction.live_pill, state.companion_controller.hitAt(pill.meter.x + 2.0, pill.meter.y + 2.0).?);
    // The bubble still opens the panel.
    try std.testing.expectEqual(controller.HitAction.open, state.companion_controller.hitAt(geometry.dock_bubble.x + 4.0, geometry.dock_bubble.y + 4.0).?);
}

test "waveform bars carry their clip so scrolled-off voice labels never paint over the header" {
    const allocator = std.testing.allocator;
    theme.applyTheme(1.0);
    var state: runtime.AppState = undefined;
    try testState(allocator, &state);
    defer deinitTestState(allocator, &state);
    const clip: palette.Rect = .{ .x = 0.0, .y = 100.0, .w = 400.0, .h = 300.0 };
    // A label whose row sits above the conversation's top edge.
    queueWaveform(&state, .{ .x = 20.0, .y = 80.0, .w = 11.0, .h = 11.0 }, color(theme.companionChrome().accent), clip);
    try std.testing.expect(state.palette_overlay_batch.commands.items.len == 5);
    for (state.palette_overlay_batch.commands.items) |command| {
        const command_clip = command.clip orelse return error.TestExpectedClip;
        try std.testing.expectEqual(clip.y, command_clip.y);
    }
}

test "a mid-turn steer reads as the user's bubble labelled steering, voice lines as voice" {
    const allocator = std.testing.allocator;
    theme.applyTheme(1.0);
    var state: runtime.AppState = undefined;
    try testState(allocator, &state);
    defer deinitTestState(allocator, &state);
    state.companion_controller.show();
    state.companion_controller.settleTransition();
    var frame: controller.Frame = .{ .has_thread = true };
    _ = frame.setOwner("companion-ui", "chat-1");
    var steer: controller.ActivityItem = .{ .kind = .user, .sequence = 1 };
    steer.author.set(runtime.AppState.COMPANION_STEER_AUTHOR);
    steer.body.set("any new thoughts");
    frame.appendActivity(steer);
    var voice: controller.ActivityItem = .{ .kind = .assistant, .sequence = 2 };
    voice.author.set("Moss (voice)");
    voice.body.set("Loud and clear.");
    frame.appendActivity(voice);
    state.companion_controller.setFrame(frame);

    render(&state, 1360.0, 860.0);
    try std.testing.expect(batchHasText(&state.palette_overlay_batch, "any new thoughts"));
    try std.testing.expect(batchHasText(&state.palette_overlay_batch, "You · steering"));
    try std.testing.expect(batchHasText(&state.palette_overlay_batch, "Moss · voice"));
    try std.testing.expect(!batchHasText(&state.palette_overlay_batch, "Steering current turn"));
}

test "an open sheet never traps clicks, keys, or the toggle outside the panel" {
    const allocator = std.testing.allocator;
    theme.applyTheme(1.0);
    var state: runtime.AppState = undefined;
    try testState(allocator, &state);
    defer deinitTestState(allocator, &state);
    defer resetNameField(allocator);
    state.companion_controller.show();
    state.companion_controller.settleTransition();
    state.companion_controller.frame_width = 1360.0;
    state.companion_controller.frame_height = 860.0;
    openCreateSheet(&state);
    registerHits(&state, computeGeometry(&state, 1360.0, 860.0));
    try std.testing.expect(ownsKeyboard(&state));

    // Ctrl+Shift+Space (and any chord) falls through to keybinds even with
    // the name field focused.
    const toggle: palette.event.KeyEvent = .{ .key = .space, .mod = .{ .ctrl = true, .shift = true } };
    try std.testing.expect(!handleSheetKeyDown(&state, &toggle));

    // A click outside the panel is not consumed and hands the keyboard back.
    try std.testing.expect(!handleMouseButton(&state, 5.0, 5.0, 1, true, 1));
    try std.testing.expect(!handleMouseButton(&state, 5.0, 5.0, 1, false, 1));
    try std.testing.expect(state.companion_controller.sheet.focus == null);
    try std.testing.expect(!ownsKeyboard(&state));
    const typed: palette.event.KeyEvent = .{ .key = .character, .codepoint = 'x', .base_codepoint = 'x' };
    try std.testing.expect(!handleSheetKeyDown(&state, &typed));
    try std.testing.expect(!handleSheetTextInput(&state, "x"));
    try std.testing.expectEqualStrings("", name_field.value());

    // The companion toggle then closes the panel, sheet and all.
    state.companion_controller.collapse();
    try std.testing.expectEqual(controller.Visibility.collapsed_chip, state.companion_controller.visibility);
    try std.testing.expectEqual(controller.Menu.none, state.companion_controller.menu);
}

test "with zero companions Create opens once per panel open and Cancel collapses the panel" {
    const allocator = std.testing.allocator;
    theme.applyTheme(1.0);
    var state: runtime.AppState = undefined;
    try testState(allocator, &state);
    defer deinitTestState(allocator, &state);
    defer resetNameField(allocator);
    state.companion_roster.loaded = true;
    state.companion_roster.count = 0;
    state.companion_controller.show();
    reconcileSheets(&state);
    try std.testing.expectEqual(controller.Menu.create, state.companion_controller.menu);

    // Closing the sheet without closing the panel does not bring it back.
    state.companion_controller.closeMenu();
    reconcileSheets(&state);
    try std.testing.expectEqual(controller.Menu.none, state.companion_controller.menu);

    // Cancel with no companion collapses the whole panel.
    state.companion_controller.show();
    state.companion_controller.create_auto_opened = false;
    reconcileSheets(&state);
    activateSheetControl(&state, .sheet_cancel, 0);
    try std.testing.expectEqual(controller.Visibility.collapsed_chip, state.companion_controller.visibility);
    try std.testing.expectEqual(controller.Menu.none, state.companion_controller.menu);
    reconcileSheets(&state);
    try std.testing.expectEqual(controller.Menu.none, state.companion_controller.menu);

    // A popover's outside click closes it and still reaches the app.
    state.companion_controller.show();
    state.companion_controller.settleTransition();
    state.companion_controller.create_auto_opened = true;
    state.companion_controller.openMenu(.companions);
    registerHits(&state, computeGeometry(&state, 1360.0, 860.0));
    try std.testing.expect(!handleMouseButton(&state, 5.0, 5.0, 1, true, 1));
    try std.testing.expectEqual(controller.Menu.none, state.companion_controller.menu);
}

test "a remote companion shows its host transcript and names where its needs wait" {
    // Live regression (Richetech desktop, companions hosted on Lightning):
    // the host transcript was fetched but never projected, so selecting
    // Juniper showed the first-run "Hi, I'm Juniper." welcome, and the
    // Needs-you tab said "All clear" under a badge counting the host's cards.
    const allocator = std.testing.allocator;
    theme.applyTheme(1.0);
    var state: runtime.AppState = undefined;
    try testState(allocator, &state);
    defer deinitTestState(allocator, &state);
    const roster = &state.companion_roster;
    roster.loaded = true;
    roster.count = 1;
    roster.active_index = 0;
    const entry = &roster.entries[0];
    entry.* = .{ .is_remote = true, .host_online = true, .needs_you = 1 };
    entry.id.set("cmp_j");
    entry.name.set("Juniper");
    entry.profile_id.set("prof-lightning");
    entry.host_id.set("prof-lightning");
    entry.host_label.set("Lightning");
    entry.thread_id.set("th-lightning");
    entry.home_workspace_id.set("verde-companions");

    // The host ids never resolve to (or erase) a local thread.
    try std.testing.expect(state.activeCompanionThreadLocation() == null);
    try std.testing.expectEqualStrings("verde-companions", entry.home_workspace_id.slice());

    // Opened, page still loading: a status row, never the welcome.
    const sync = &state.remote_companion_sync;
    sync.active_remote_chat.resetFor("prof-lightning", "cmp_j", "verde-companions", "th-lightning");
    sync.active_chat_revision +%= 1;
    state.syncRemoteCompanionFrame(entry);
    openTestPanel(&state, 1360.0, 860.0);
    state.companion_controller.expanded = true;
    state.companion_controller.full_tab = .needs_you;
    render(&state, 1360.0, 860.0);
    try std.testing.expect(!batchHasText(&state.palette_overlay_batch, "Hi, I'm Juniper."));
    try std.testing.expect(batchHasText(&state.palette_overlay_batch, "Loading this conversation from Lightning"));
    try std.testing.expect(batchHasText(&state.palette_overlay_batch, "1 waiting on Lightning"));
    try std.testing.expect(!batchHasText(&state.palette_overlay_batch, "All clear"));

    // The host's newest page arrives (mobile prompt, reply, tool row).
    const chat = &sync.active_remote_chat;
    chat.loading = false;
    const rows = [_][3][]const u8{
        .{ "user", "You", "How do I get the reviewer password?" },
        .{ "assistant", "Codex", "Run the reviewer command on Lightning." },
        .{ "system", "MCP tool", "Input: verde.list_hosts" },
    };
    for (rows, 0..) |row, index| {
        chat.messages[index] = .{};
        chat.messages[index].role.set(row[0]);
        chat.messages[index].author.set(row[1]);
        chat.messages[index].body.set(row[2]);
    }
    chat.messages[2].tool_call_id.set("call-1");
    chat.messages[2].tool_call_kind.set("mcp");
    chat.messages[2].tool_call_status.set("completed");
    chat.message_count = rows.len;
    sync.active_chat_revision +%= 1;
    state.syncRemoteCompanionFrame(entry);
    const frame = &state.companion_controller.presentation;
    try std.testing.expectEqualStrings("prof-lightning", frame.workspace_id.slice());
    try std.testing.expectEqualStrings("Run the reviewer command on Lightning.", frame.answer.slice());
    try std.testing.expectEqualStrings("How do I get the reviewer password?", frame.objective.slice());
    try std.testing.expect(frame.activity_count >= 2);
    state.companion_controller.full_tab = .crew;
    state.palette_overlay_batch.clear();
    render(&state, 1360.0, 860.0);
    try std.testing.expect(!batchHasText(&state.palette_overlay_batch, "Hi, I'm Juniper."));
    try std.testing.expect(batchHasText(&state.palette_overlay_batch, "Run the reviewer command on Lightning."));

    // Unchanged host page: the frame is not rebuilt (scroll/selection kept).
    state.companion_controller.conversation_scroll_y = 12.0;
    state.syncRemoteCompanionFrame(entry);
    try std.testing.expectEqual(@as(f32, 12.0), state.companion_controller.conversation_scroll_y);

    // Host reports nothing waiting: "All clear" is true again.
    entry.needs_you = 0;
    state.companion_controller.full_tab = .needs_you;
    state.palette_overlay_batch.clear();
    render(&state, 1360.0, 860.0);
    try std.testing.expect(batchHasText(&state.palette_overlay_batch, "All clear"));
}

test "a message to a paired machine that is not sent stays in its own companion's box, with the reason" {
    const allocator = std.testing.allocator;
    theme.applyTheme(1.0);
    var state: runtime.AppState = undefined;
    try testState(allocator, &state);
    defer deinitTestState(allocator, &state);
    var service: @typeInfo(@TypeOf(state.runtime_service.?)).pointer.child = undefined;
    state.runtime_service = &service;
    defer state.runtime_service = null;
    addTestCompanion(&state, 0, "cmp_fern", "Fern");
    addTestCompanion(&state, 1, "cmp_moss", "Moss");
    for (state.companion_roster.entries[0..2]) |*entry| {
        entry.is_remote = true;
        entry.host_online = false;
        entry.profile_id.set("prof-lightning");
        entry.host_id.set("prof-lightning");
        entry.host_label.set("Lightning");
        entry.thread_id.set(entry.id.slice());
    }
    openTestPanel(&state, 1360.0, 860.0);
    render(&state, 1360.0, 860.0);

    // Typed and sent while Lightning is away.
    const box = &state.companion_composer;
    try box.setText(allocator, "hello Fern");
    const on_event = box.callbacks.on_event.?;
    on_event(box.callbacks.context, .{ .text_changed = "hello Fern" });
    on_event(box.callbacks.context, .{ .submitted = "hello Fern" });
    state.palette_overlay_batch.clear();
    render(&state, 1360.0, 860.0);
    try std.testing.expectEqualStrings("hello Fern", box.text());
    try std.testing.expect(batchHasText(&state.palette_overlay_batch, "Not sent: Lightning is offline."));

    // Moss has her own box, and it shows nothing of Fern's.
    state.companion_roster.active_index = 1;
    state.palette_overlay_batch.clear();
    render(&state, 1360.0, 860.0);
    try std.testing.expectEqualStrings("", box.text());
    try std.testing.expect(!batchHasText(&state.palette_overlay_batch, "Not sent"));
    on_event(box.callbacks.context, .{ .text_changed = "for Moss" });

    // Closing the panel changes nothing.
    state.companion_roster.active_index = 0;
    state.companion_controller.visibility = .collapsed_chip;
    openTestPanel(&state, 1360.0, 860.0);
    state.palette_overlay_batch.clear();
    render(&state, 1360.0, 860.0);
    try std.testing.expectEqualStrings("hello Fern", box.text());
    try std.testing.expect(batchHasText(&state.palette_overlay_batch, "Not sent: Lightning is offline."));
    try std.testing.expectEqualStrings("for Moss", state.remote_companion_sync.outbox.draft(&state.companion_roster.entries[1]));
}

test "a companion on a paired machine keeps her name until it agrees, and a refused change says why" {
    const allocator = std.testing.allocator;
    theme.applyTheme(1.0);
    var state: runtime.AppState = undefined;
    try testState(allocator, &state);
    defer deinitTestState(allocator, &state);
    var storage: @typeInfo(@TypeOf(state.storage)).pointer.child = undefined;
    storage.pref_path = "/tmp/verde-companion-ui-unused";
    state.storage = &storage;
    // Never ask a real daemon for the list.
    state.companion_roster.loaded = true;
    state.companion_sync.last_list_started_ms = std.math.maxInt(i64);
    addTestCompanion(&state, 0, "cmp_fern", "Fern");
    const fern = &state.companion_roster.entries[0];
    fern.is_remote = true;
    fern.profile_id.set("prof-lightning");
    fern.host_label.set("Lightning");
    openTestPanel(&state, 1360.0, 860.0);

    state.finishCompanionRename("Moss");
    try std.testing.expectEqualStrings("Fern", fern.name.slice());
    try std.testing.expectEqualStrings("Not renamed: Lightning is offline.", errorMessage(&state));
    render(&state, 1360.0, 860.0);
    try std.testing.expect(batchHasText(&state.palette_overlay_batch, "Not renamed: Lightning is offline."));

    state.removeActiveCompanion();
    state.removeActiveCompanion();
    try std.testing.expectEqualStrings("Not deleted: Lightning is offline.", errorMessage(&state));

    // With the panel closed the notice names her.
    state.companion_controller.visibility = .collapsed_chip;
    state.finishCompanionRename("Moss");
    try std.testing.expectEqualStrings("Fern: Not renamed: Lightning is offline.", std.mem.sliceTo(&state.sidebar_notice_storage, 0));
}

test "full view needs-you cards carry their actions and activity and memory render" {
    const allocator = std.testing.allocator;
    theme.applyTheme(1.0);
    var state: runtime.AppState = undefined;
    try testState(allocator, &state);
    defer deinitTestState(allocator, &state);
    openTestPanel(&state, 2000.0, 900.0);
    state.companion_controller.expanded = true;
    const companion = &state.companion_controller;
    addTestCompanion(&state, 0, "cmp_j", "Juniper");
    // What its machine reports: the badge counts that, not the cards drawn.
    state.companion_roster.entries[0].needs_you = 2;
    companion.card_count = 2;
    companion.cards[0] = .{ .kind = .workspace_request };
    companion.cards[0].title.set("Juniper wants a new workspace");
    companion.cards[0].summary.set("Access verde-mobile?");
    companion.cards[1] = .{ .kind = .routine_proposal };
    companion.cards[1].title.set("Weekly notes summary");
    const geometry = computeGeometry(&state, 2000.0, 900.0);
    registerHits(&state, geometry);
    // Allow once / Add / Deny, then Approve / Deny.
    try std.testing.expectEqual(@as(usize, 5), countHits(&state, .card_action));
    render(&state, 2000.0, 900.0);
    try std.testing.expect(batchHasText(&state.palette_overlay_batch, "Allow once"));
    try std.testing.expect(batchHasText(&state.palette_overlay_batch, "Add to Juniper's workspaces"));
    // Underlined tab with a count badge.
    try std.testing.expect(batchHasText(&state.palette_overlay_batch, "Needs you"));
    try std.testing.expect(batchHasText(&state.palette_overlay_batch, "2"));

    companion.full_tab = .activity;
    companion.activity_event_count = 1;
    companion.activity_events[0] = .{ .ts_ms = platform_runtime.unixTimestampMs() };
    companion.activity_events[0].kind.set("chat_opened");
    companion.activity_events[0].summary.set("Opened Fix CI flake in verde");
    state.palette_overlay_batch.clear();
    render(&state, 2000.0, 900.0);
    try std.testing.expect(batchHasText(&state.palette_overlay_batch, "Opened Fix CI flake in verde"));

    companion.full_tab = .memory;
    companion.memory_file = 0;
    defer memory_panel.reset(allocator);
    state.applyCompanionRead(.memory, "cmp_j", "{\"soul\":\"Calm and brief.\",\"user\":\"\",\"memory\":\"\"}");
    registerHits(&state, computeGeometry(&state, 2000.0, 900.0));
    try std.testing.expectEqual(@as(usize, 1), countHits(&state, .memory_text));
    state.palette_overlay_batch.clear();
    render(&state, 2000.0, 900.0);
    try std.testing.expect(batchHasText(&state.palette_overlay_batch, "Calm and brief."));
    try std.testing.expect(batchHasText(&state.palette_overlay_batch, "SOUL.md"));
}

test "side panel approvals show the request, and only open the chat when it is cut" {
    const allocator = std.testing.allocator;
    theme.applyTheme(1.0);
    var state: runtime.AppState = undefined;
    try testState(allocator, &state);
    defer deinitTestState(allocator, &state);
    addTestCompanion(&state, 0, "cmp_j", "Juniper");
    openTestPanel(&state, 2000.0, 900.0);
    const companion = &state.companion_controller;
    defer drawn_approval = .{};

    const card: palette.Rect = .{ .x = 0, .y = 0, .w = 400, .h = APPROVAL_HEIGHT };
    const buttons = approvalButtons(card);
    for ([_]struct { body: []const u8, cut: bool, shown: bool }{
        .{ .body = "make all\nCodex says: Build", .cut = false, .shown = true },
        .{ .body = "make …\nCut. Open the chat to read all of it.", .cut = true, .shown = false },
        // More lines than there is room for.
        .{ .body = "1\n2\n3\n4\n5", .cut = false, .shown = false },
    }, 1..) |case, key| {
        companion.presentation.approval_key = key;
        companion.presentation.approval_title.set("Codex wants to run a command");
        companion.presentation.approval_body = .{};
        companion.presentation.approval_body.set(case.body);
        companion.presentation.approval_cut = case.cut;
        state.palette_overlay_batch.clear();
        renderApprovalCard(&state, card, buttons[0], buttons[1]);
        try std.testing.expectEqual(@as(?u64, key), drawn_approval.key);
        try std.testing.expectEqual(!case.shown, drawn_approval.cut);
        try std.testing.expectEqual(case.shown, batchHasText(&state.palette_overlay_batch, "Approve"));
        try std.testing.expectEqual(!case.shown, batchHasText(&state.palette_overlay_batch, "Cut. Open the chat to read all of it."));
    }

    // A crew card: cut, it offers to open or deny. Its buttons belong to the
    // card that was drawn.
    state.applyCompanionRead(.needs_you, "cmp_j",
        \\{"cards":[{"kind":"approval","id":"a","companion_id":"cmp_j","title":"Fix CI","summary":"make all","cut":false,"turn_id":"t","call_id":"c"},
        \\ {"kind":"approval","id":"b","companion_id":"cmp_j","title":"Fix CI","summary":"make …","cut":true,"turn_id":"t","call_id":"d"}]}
    );
    try std.testing.expectEqual(@as(usize, 2), companion.card_count);
    var labels: [MAX_CARD_BUTTONS][]const u8 = undefined;
    try std.testing.expectEqualStrings("Approve", cardButtons(&state, &companion.cards[0], &labels)[0]);
    const offered = cardButtons(&state, &companion.cards[1], &labels);
    try std.testing.expectEqual(@as(usize, 2), offered.len);
    try std.testing.expectEqualStrings("View details", offered[0]);
    try std.testing.expectEqualStrings("Deny", offered[1]);
    drawn_cards = @splat(0);
    const queued = state.companion_sync.queue_len;
    handleCardAction(&state, 0, 0);
    try std.testing.expectEqual(queued, state.companion_sync.queue_len);
    try std.testing.expect(state.companion_sync.job == null);
}

/// The body of the newest `companion.memory.write` request.
fn sentMemoryBody(state: *runtime.AppState, arena: std.mem.Allocator) ![]const u8 {
    return sentMemoryField(state, arena, "body");
}

fn sentMemoryField(state: *runtime.AppState, arena: std.mem.Allocator, name: []const u8) ![]const u8 {
    const sync = &state.companion_sync;
    const json = if (sync.queue_len > 0) sync.queue[sync.queue_len - 1].params_json else (sync.job orelse return error.TestNothingSent).params_json;
    const params = try std.json.parseFromSliceLeaky(std.json.Value, arena, json, .{});
    return params.object.get(name).?.string;
}

test "memory editor loads, edits and saves files past 16 KB byte for byte" {
    const storage_mod = @import("../state/storage.zig");
    const allocator = std.testing.allocator;
    theme.applyTheme(1.0);
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPath(std.testing.io, &path_buf);
    var storage = try storage_mod.Storage.initWithPrefPath(allocator, path_buf[0..path_len]);
    defer storage.deinit();

    // Multibyte text straddling the old 16 KB cap, exactly 64 KB, and more
    // lines than the old layout held (with tabs and CRLF line endings).
    var straddling: std.ArrayList(u8) = .empty;
    try straddling.appendNTimes(arena, 'a', 16 * 1024 - 1);
    try straddling.appendSlice(arena, "é€🦊 after the old limit\n");
    try straddling.appendNTimes(arena, 'b', 9_000);
    const full = try arena.alloc(u8, 64 * 1024);
    for (full, 0..) |*byte, index| byte.* = if (index % 80 == 79) '\n' else 'c';
    var many: std.ArrayList(u8) = .empty;
    for (0..3000) |index| try many.print(arena, "\t{d} ü\r\n", .{index});

    for ([_][]const u8{ straddling.items, full, many.items }, 0..) |body, file| {
        var state: runtime.AppState = undefined;
        try testState(allocator, &state);
        defer deinitTestState(allocator, &state);
        defer memory_panel.reset(allocator);
        state.storage = &storage;
        addTestCompanion(&state, 0, "cmp_j", "Juniper");
        openTestPanel(&state, 2000.0, 900.0);
        const companion = &state.companion_controller;
        companion.expanded = true;
        companion.full_tab = .memory;
        companion.memory_file = file;
        const key = ([_][]const u8{ "soul", "user", "memory" })[file];
        var reply: std.json.ObjectMap = .empty;
        for ([_][]const u8{ "soul", "user", "memory" }) |name| try reply.put(arena, name, .{ .string = "" });
        try reply.put(arena, key, .{ .string = body });
        state.applyCompanionRead(.memory, "cmp_j", try std.json.Stringify.valueAlloc(arena, std.json.Value{ .object = reply }, .{}));
        registerHits(&state, computeGeometry(&state, 2000.0, 900.0));
        const editor = memory_panel.editorFor(file);
        try std.testing.expectEqualStrings(body, editor.value());

        // Edit in place (one byte at the start keeps the 64 KB file at its
        // cap), scroll to the end, and draw the last line.
        editor.field.moveTo(0, false);
        editor.field.moveTo(1, true);
        memory_panel.activate(&state, .memory_text, 0);
        try std.testing.expect(inspectorWantsTextInput(&state));
        try std.testing.expect(handleInspectorTextInput(&state, "Z"));
        const end_key: palette.event.KeyEvent = .{ .key = .end, .mod = .{ .ctrl = true } };
        try std.testing.expect(handleInspectorKeyDown(&state, &end_key));
        render(&state, 2000.0, 900.0);
        const last = std.mem.trimEnd(u8, body, "\r\n");
        try std.testing.expect(batchHasText(&state.palette_overlay_batch, last[last.len - 6 ..]));

        const edited = try arena.dupe(u8, body);
        edited[0] = 'Z';
        const save_key: palette.event.KeyEvent = .{ .key = .s, .mod = .{ .ctrl = true } };
        try std.testing.expect(handleInspectorKeyDown(&state, &save_key));
        try std.testing.expectEqualStrings(edited, try sentMemoryBody(&state, arena));

        // At the cap more text is refused, never clipped.
        if (body.len == full.len) {
            _ = handleInspectorTextInput(&state, "€");
            try std.testing.expectEqualStrings(edited, editor.value());
            try std.testing.expect(editor.refused);
        }
    }
}

test "memory drafts survive reads, failed saves and companion switches, and partial files are never saved" {
    const storage_mod = @import("../state/storage.zig");
    const allocator = std.testing.allocator;
    theme.applyTheme(1.0);
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPath(std.testing.io, &path_buf);
    var storage = try storage_mod.Storage.initWithPrefPath(allocator, path_buf[0..path_len]);
    defer storage.deinit();
    var state: runtime.AppState = undefined;
    try testState(allocator, &state);
    defer deinitTestState(allocator, &state);
    defer memory_panel.reset(allocator);
    state.storage = &storage;
    addTestCompanion(&state, 0, "cmp_a", "Juniper");
    addTestCompanion(&state, 1, "cmp_b", "Otto");
    openTestPanel(&state, 2000.0, 900.0);
    const companion = &state.companion_controller;
    companion.expanded = true;
    companion.full_tab = .memory;
    companion.memory_file = 0;
    const docs = &companion.memory_docs;
    const first = "{\"soul\":\"one\",\"user\":\"\",\"memory\":\"\"}";
    state.applyCompanionRead(.memory, "cmp_a", first);
    memory_panel.sync(&state);
    const editor = memory_panel.editorFor(0);
    memory_panel.activate(&state, .memory_text, 0);
    try std.testing.expect(handleInspectorTextInput(&state, "my "));

    // A background read and a refused save both leave the draft.
    state.applyCompanionRead(.memory, "cmp_a", first);
    memory_panel.sync(&state);
    try std.testing.expectEqualStrings("my one", editor.value());
    memory_panel.save(&state);
    try std.testing.expect(docs.saving != null);
    docs.finishSave(false, "Refused.");
    state.applyCompanionRead(.memory, "cmp_a", first);
    memory_panel.sync(&state);
    try std.testing.expectEqualStrings("my one", editor.value());

    // Another companion never shows or saves it; coming back restores it.
    state.companion_roster.active_index = 1;
    memory_panel.sync(&state);
    memory_panel.save(&state);
    try std.testing.expect(docs.saving == null);
    try std.testing.expectEqualStrings("", editor.value());
    state.applyCompanionRead(.memory, "cmp_b", "{\"soul\":\"otto\",\"user\":\"\",\"memory\":\"\"}");
    memory_panel.sync(&state);
    try std.testing.expectEqualStrings("otto", editor.value());
    state.companion_roster.active_index = 0;
    memory_panel.sync(&state);
    state.applyCompanionRead(.memory, "cmp_a", first);
    memory_panel.sync(&state);
    try std.testing.expectEqualStrings("my one", editor.value());

    // The companion wrote to the file meanwhile: Save sends nothing until the
    // user reloads, and offers to copy the draft first.
    const newer = "{\"soul\":\"one, and more\",\"user\":\"\",\"memory\":\"\"}";
    const fits = "{\"soul\":\"my one\",\"user\":\"\",\"memory\":\"\"}";
    state.applyCompanionRead(.memory, "cmp_a", newer);
    memory_panel.save(&state);
    try std.testing.expect(docs.saving == null);
    try std.testing.expectEqualStrings("my one", editor.value());
    registerHits(&state, computeGeometry(&state, 2000.0, 900.0));
    try std.testing.expectEqual(@as(usize, 3), countHits(&state, .memory_save));
    state.palette_overlay_batch.clear();
    render(&state, 2000.0, 900.0);
    try std.testing.expect(batchHasText(&state.palette_overlay_batch, "Reload, drop my draft"));
    memory_panel.activate(&state, .memory_save, 2);
    try std.testing.expectEqualStrings("one, and more", editor.value());
    registerHits(&state, computeGeometry(&state, 2000.0, 900.0));
    try std.testing.expectEqual(@as(usize, 1), countHits(&state, .memory_save));
    try std.testing.expect(handleInspectorTextInput(&state, "x"));
    memory_panel.save(&state);
    try std.testing.expect(docs.saving != null);
    const expected = @import("../daemon/companion_log.zig").fingerprint("one, and more");
    try std.testing.expectEqualStrings(&expected, try sentMemoryField(&state, arena, "expected_fingerprint"));
    docs.finishSave(false, "Refused.");
    state.applyCompanionRead(.memory, "cmp_a", fits);
    memory_panel.sync(&state);
    memory_panel.activate(&state, .memory_save, 2);
    try std.testing.expect(handleInspectorTextInput(&state, "y"));

    // Once saved, the next read replaces the text again.
    memory_panel.save(&state);
    docs.finishSave(true, "");
    memory_panel.sync(&state);
    state.applyCompanionRead(.memory, "cmp_a", "{\"soul\":\"two\",\"user\":\"\",\"memory\":\"\"}");
    memory_panel.sync(&state);
    try std.testing.expectEqualStrings("two", editor.value());

    // Over the cap: shown whole, read-only, and Save says why.
    const big = try arena.alloc(u8, 64 * 1024 + 1);
    @memset(big, 'x');
    state.applyCompanionRead(.memory, "cmp_a", try std.json.Stringify.valueAlloc(arena, .{ .soul = big, .user = "", .memory = "" }, .{}));
    memory_panel.sync(&state);
    try std.testing.expectEqualStrings(big, editor.value());
    editor.focused = true;
    _ = handleInspectorTextInput(&state, "y");
    try std.testing.expectEqualStrings(big, editor.value());
    memory_panel.save(&state);
    try std.testing.expect(docs.saving == null);
    render(&state, 2000.0, 900.0);
    try std.testing.expect(batchHasText(&state.palette_overlay_batch, "over the 64 KB limit"));
}

const skill_store = @import("../state/companion_skills.zig");

/// A frame: ticks the panel (which sends or applies requests) and lays it out.
fn skillsFrame(state: *runtime.AppState) void {
    skills_panel.tick(state, inspectorTabShown(state, .skills));
    registerHits(state, computeGeometry(state, 2000.0, 900.0));
    state.palette_overlay_batch.clear();
    render(state, 2000.0, 900.0);
}

fn expectSkillsText(state: *runtime.AppState, needle: []const u8) !void {
    if (batchHasText(&state.palette_overlay_batch, needle)) return;
    std.debug.print("not drawn: {s}\n", .{needle});
    return error.TestExpectedEqual;
}

fn pressSkillControl(state: *runtime.AppState, control: skills_panel.Control) !void {
    const companion = &state.companion_controller;
    const hit = for (companion.hits[0..companion.hit_count]) |hit| {
        if (hit.action == .skill_control and hit.index == @backingInt(control)) break hit;
    } else return error.TestControlMissing;
    const x = hit.rect.x + hit.rect.w * 0.5;
    const y = hit.rect.y + hit.rect.h * 0.5;
    try std.testing.expectEqual(@as(?palette.platform.CursorShape, .pointer), systemCursorAt(state, x, y));
    try std.testing.expectEqual(@as(?controller.HitAction, .skill_control), companion.hitAt(x, y));
    skills_panel.press(state, inspectorTabBody(state), hit.action, hit.index, x, y, 1);
    skillsFrame(state);
}

const TEST_SKILL_LIST =
    \\{"result":{"skills":[{"name":"deploy","description":"Ships the site","path":"/s/deploy/SKILL.md","legacy":false,"other_files":2,"fingerprint":"f1","problem":null},
    \\{"name":"odd","description":"","path":"/s/odd/SKILL.md","legacy":false,"other_files":0,"fingerprint":"g1","problem":"name_mismatch"}],"total":2}}
;

/// The Skills tab in the sidecar with `TEST_SKILL_LIST` loaded.
fn openSkillsTab(allocator: std.mem.Allocator, state: *runtime.AppState) !void {
    addTestCompanion(state, 0, "cmp_a", "Juniper");
    openTestPanel(state, 2000.0, 900.0);
    state.companion_controller.identity.name.set("Juniper");
    state.companion_controller.expanded = true;
    state.companion_controller.full_tab = .skills;
    skills_panel.reset(allocator);
    skill_store.reset();
    skill_store.captureRequests();
    skillsFrame(state);
    try expectSkillsText(state, "Loading skills");
    skill_store.deliver(TEST_SKILL_LIST);
    skillsFrame(state);
}

fn openTestSkill(state: *runtime.AppState, content: []const u8) !void {
    skills_panel.activate(state, .skill_row, 0);
    skillsFrame(state);
    try std.testing.expectEqual(skill_store.Kind.read, skill_store.lastRequest().?.kind);
    try deliverSkill(content, "f1");
    skillsFrame(state);
    try std.testing.expectEqualStrings(content, skills_panel.editorText());
}

fn deliverSkill(content: []const u8, fingerprint: []const u8) !void {
    const json = try std.json.Stringify.valueAlloc(std.testing.allocator, .{ .result = .{ .name = "deploy", .path = "p", .legacy = false, .content = content, .fingerprint = fingerprint } }, .{});
    defer std.testing.allocator.free(json);
    skill_store.deliver(json);
}

test "skills tab lists skills, opens them from the keyboard, and reports problems, empty and old daemons" {
    const allocator = std.testing.allocator;
    theme.applyTheme(1.0);
    var state: runtime.AppState = undefined;
    try testState(allocator, &state);
    defer deinitTestState(allocator, &state);
    defer skill_store.reset();
    defer skills_panel.reset(allocator);
    try openSkillsTab(allocator, &state);
    const companion = &state.companion_controller;
    try expectSkillsText(&state, "Ships the site");
    try expectSkillsText(&state, "The name inside the file");
    try std.testing.expectEqual(@as(usize, 2), countHits(&state, .skill_row));

    companion.main_focus = for (companion.main_stops[0..companion.main_stop_count]) |stop| {
        if (stop.action == .skill_row) break stop;
    } else return error.TestStopMissing;
    companion.main_focus_visible = true;
    const down: palette.event.KeyEvent = .{ .key = .down };
    const up: palette.event.KeyEvent = .{ .key = .up };
    const enter: palette.event.KeyEvent = .{ .key = .@"return" };
    const escape: palette.event.KeyEvent = .{ .key = .escape };
    try std.testing.expect(handleMainViewKeyDown(&state, &down));
    try std.testing.expectEqual(@as(usize, 1), companion.main_focus.?.index);
    try std.testing.expect(handleMainViewKeyDown(&state, &up));
    try std.testing.expect(handleMainViewKeyDown(&state, &enter));
    try std.testing.expectEqual(controller.HitAction.skill_control, companion.main_focus.?.action);
    skillsFrame(&state);
    try deliverSkill("---\nname: deploy\n---\nPush it.\n", "f1");
    skillsFrame(&state);
    try expectSkillsText(&state, "Push it.");
    // Text is selectable but takes no typing until Edit.
    skills_panel.activate(&state, .skill_text, 0);
    try std.testing.expect(!inspectorWantsTextInput(&state));
    _ = handleInspectorTextInput(&state, "x");
    try std.testing.expectEqualStrings("---\nname: deploy\n---\nPush it.\n", skills_panel.editorText());
    // Escape: text, then back to the list's row, then out.
    try std.testing.expect(handleInspectorKeyDown(&state, &escape));
    try std.testing.expect(handleMainViewKeyDown(&state, &escape));
    try std.testing.expectEqual(controller.HitAction.skill_row, companion.main_focus.?.action);
    try std.testing.expect(handleMainViewKeyDown(&state, &escape));
    try std.testing.expect(companion.main_focus == null);

    skill_store.requestRefresh();
    skillsFrame(&state);
    skill_store.deliver("{\"result\":{\"skills\":[],\"total\":0}}");
    skillsFrame(&state);
    try expectSkillsText(&state, "No skills yet");
    skill_store.requestRefresh();
    skillsFrame(&state);
    skill_store.deliver("{\"error\":{\"code\":\"skill_unreadable\",\"message\":\"The skills folder can't be read.\"}}");
    skillsFrame(&state);
    try expectSkillsText(&state, "The skills folder can't be read.");
    try pressSkillControl(&state, .retry);
    skill_store.deliver("{\"error\":{\"code\":\"unknown_method\",\"message\":\"\"}}");
    skillsFrame(&state);
    try expectSkillsText(&state, "update");
    try std.testing.expectEqual(@as(usize, 0), countHits(&state, .skill_row));
}

test "skill drafts survive refreshes, conflicts and companion switches, and saves name the opened version" {
    const allocator = std.testing.allocator;
    theme.applyTheme(1.0);
    var state: runtime.AppState = undefined;
    try testState(allocator, &state);
    defer deinitTestState(allocator, &state);
    defer skill_store.reset();
    defer skills_panel.reset(allocator);
    try openSkillsTab(allocator, &state);
    addTestCompanion(&state, 1, "cmp_b", "Otto");
    try openTestSkill(&state, "one");
    try pressSkillControl(&state, .edit);
    try std.testing.expect(inspectorWantsTextInput(&state));
    try std.testing.expect(handleInspectorTextInput(&state, "my "));

    // The file changes underneath: the refresh re-reads it but keeps the draft.
    const changed = try std.mem.replaceOwned(u8, allocator, TEST_SKILL_LIST, "\"f1\"", "\"f2\"");
    defer allocator.free(changed);
    skill_store.requestRefresh();
    skillsFrame(&state);
    skill_store.deliver(changed);
    skillsFrame(&state);
    skillsFrame(&state);
    try std.testing.expectEqual(skill_store.Kind.read, skill_store.lastRequest().?.kind);
    try deliverSkill("two", "f2");
    skillsFrame(&state);
    try std.testing.expectEqualStrings("my one", skills_panel.editorText());
    try expectSkillsText(&state, "changed since you opened it");

    // Saving still names the version the draft started from, so it is refused.
    try pressSkillControl(&state, .save);
    try std.testing.expectEqual(skill_store.Kind.write, skill_store.lastRequest().?.kind);
    try std.testing.expectEqualStrings("{\"id\":\"cmp_a\",\"name\":\"deploy\",\"content\":\"my one\",\"expected_fingerprint\":\"f1\"}", skill_store.lastRequest().?.params_json);
    skill_store.deliver("{\"error\":{\"code\":\"skill_conflict\",\"message\":\"This skill changed.\"}}");
    skillsFrame(&state);
    try std.testing.expectEqualStrings("my one", skills_panel.editorText());
    try std.testing.expect(skills_panel.isEditing());

    // Another companion never shows the draft; coming back restores it.
    state.companion_roster.active_index = 1;
    skillsFrame(&state);
    try std.testing.expectEqualStrings("", skills_panel.editorText());
    skill_store.deliver("{\"result\":{\"skills\":[],\"total\":0}}");
    state.companion_roster.active_index = 0;
    skillsFrame(&state);
    skillsFrame(&state);
    skill_store.deliver(changed);
    skillsFrame(&state);
    try expectSkillsText(&state, "Unsaved draft");
    skills_panel.activate(&state, .skill_row, 0);
    skillsFrame(&state);
    try deliverSkill("two", "f2");
    skillsFrame(&state);
    skillsFrame(&state);
    try std.testing.expectEqualStrings("my one", skills_panel.editorText());

    // Reload is the user's choice; after it an edit saves over the new version.
    try pressSkillControl(&state, .reload);
    try std.testing.expectEqualStrings("my one", skills_panel.editorText());
    try deliverSkill("two", "f2");
    skillsFrame(&state);
    try std.testing.expectEqualStrings("two", skills_panel.editorText());
    try pressSkillControl(&state, .edit);
    try std.testing.expect(handleInspectorTextInput(&state, "x"));
    // Cancel asks before dropping changes.
    try pressSkillControl(&state, .cancel);
    try std.testing.expect(skills_panel.isEditing());
    try expectSkillsText(&state, "Discard changes?");
    // Going back to the text withdraws the question; Ctrl+S saves from there.
    skills_panel.activate(&state, .skill_text, 0);
    skillsFrame(&state);
    try std.testing.expect(!batchHasText(&state.palette_overlay_batch, "Discard changes?"));
    const save_key: palette.event.KeyEvent = .{ .key = .s, .mod = .{ .ctrl = true } };
    try std.testing.expect(handleInspectorKeyDown(&state, &save_key));
    skillsFrame(&state);
    try std.testing.expect(std.mem.indexOf(u8, skill_store.lastRequest().?.params_json, "\"expected_fingerprint\":\"f2\"") != null);
    skill_store.deliver("{\"result\":{\"revision\":3,\"name\":\"deploy\",\"fingerprint\":\"f3\"}}");
    skillsFrame(&state);
    try std.testing.expect(!skills_panel.isEditing());
    try std.testing.expectEqualStrings("xtwo", skills_panel.editorText());
}

test "removing a skill asks first, names its other files, and tells when an older copy takes over" {
    const allocator = std.testing.allocator;
    theme.applyTheme(1.0);
    var state: runtime.AppState = undefined;
    try testState(allocator, &state);
    defer deinitTestState(allocator, &state);
    defer skill_store.reset();
    defer skills_panel.reset(allocator);
    try openSkillsTab(allocator, &state);
    try openTestSkill(&state, "one");
    try pressSkillControl(&state, .remove);
    try std.testing.expect(skill_store.lastRequest().?.kind != .remove);
    try expectSkillsText(&state, "Remove the skill “deploy” from Juniper?");
    try expectSkillsText(&state, "2 other files");
    try pressSkillControl(&state, .keep);
    try pressSkillControl(&state, .remove);
    try pressSkillControl(&state, .remove_confirm);
    try std.testing.expectEqualStrings("{\"id\":\"cmp_a\",\"name\":\"deploy\"}", skill_store.lastRequest().?.params_json);
    try std.testing.expectEqual(skill_store.Kind.remove, skill_store.lastRequest().?.kind);
    skill_store.deliver("{\"result\":{\"revision\":4,\"name\":\"deploy\",\"legacy_remains\":true}}");
    skillsFrame(&state);
    try expectSkillsText(&state, "An older copy of it is now in use.");
    try std.testing.expectEqual(@as(usize, 0), countHits(&state, .skill_text));
}

test "skills tab lays out inside narrow and wide panels, scrolls, and follows a remote companion's host" {
    const allocator = std.testing.allocator;
    theme.applyTheme(1.0);
    var state: runtime.AppState = undefined;
    try testState(allocator, &state);
    defer deinitTestState(allocator, &state);
    defer skill_store.reset();
    defer skills_panel.reset(allocator);
    try openSkillsTab(allocator, &state);
    const companion = &state.companion_controller;
    var rows: std.ArrayList(u8) = .empty;
    defer rows.deinit(allocator);
    try rows.appendSlice(allocator, "{\"result\":{\"skills\":[");
    for (0..64) |index| try rows.print(allocator, "{s}{{\"name\":\"skill-{d}\",\"description\":\"Does a rather long thing in many words, again and again, so that it wraps\",\"path\":\"p\",\"other_files\":0,\"fingerprint\":\"f\"}}", .{ if (index > 0) "," else "", index });
    try rows.appendSlice(allocator, "],\"total\":70}}");
    skill_store.requestRefresh();
    skillsFrame(&state);
    skill_store.deliver(rows.items);
    skillsFrame(&state);
    const body = inspectorTabBody(&state);
    for ([_]f32{ 220.0, 700.0 }) |width| {
        companion.hit_count = 0;
        companion.main_stop_count = 0;
        const area: palette.Rect = .{ .x = body.x, .y = body.y, .w = width, .h = 300.0 };
        skills_panel.registerHits(&state, area);
        try std.testing.expect(companion.hit_count > 0);
        for (companion.hits[0..companion.hit_count]) |hit| {
            try std.testing.expect(hit.rect.x >= area.x and hit.rect.x + hit.rect.w <= area.x + area.w + 0.5);
            try std.testing.expect(hit.rect.y >= area.y and hit.rect.y + hit.rect.h <= area.y + area.h + 0.5);
        }
        // Every row is reachable with the keyboard, also below the fold.
        try std.testing.expectEqual(@as(usize, 64), companion.main_stop_count);
    }
    skillsFrame(&state);
    try std.testing.expect(handleWheel(&state, body.x + 20.0, body.y + 20.0, -500.0));
    skillsFrame(&state);
    try expectSkillsText(&state, "skill-63");
    try expectSkillsText(&state, "Showing 64 of 70 skills.");

    // The same id on a paired host is another companion: ask that host only.
    state.companion_roster.entries[0].is_remote = true;
    state.companion_roster.entries[0].profile_id.set("host-1");
    skillsFrame(&state);
    try std.testing.expectEqualStrings("host-1", skill_store.lastRequest().?.target.host.slice());
    try std.testing.expectEqual(@as(usize, 0), countHits(&state, .skill_row));
    skill_store.deliver("{\"error\":{\"code\":\"forbidden\",\"message\":\"\"}}");
    skillsFrame(&state);
    try expectSkillsText(&state, "needs a newer Verde");
}

test "companion main view uses only the unified inspector geometry" {
    const allocator = std.testing.allocator;
    var state: runtime.AppState = undefined;
    try testState(allocator, &state);
    defer deinitTestState(allocator, &state);
    try state.project_controller.projects.append(allocator, try runtime.Project.init(allocator, companion_roster.HOME_WORKSPACE_ID, "Companions", "/tmp/companions", 0));
    state.project_controller.selected_index = 1;
    state.companion_roster.loaded = true;
    state.companion_roster.count = 1;
    const layout = &state.project_controller.projects.items[1].workspace_layout;
    const panel = try layout.sidePanelMutable(allocator, layout.focusedTabId().?);
    const previous_body = inspector_body;
    const previous_header = main_header_rect;
    defer {
        inspector_body = previous_body;
        main_header_rect = previous_header;
    }
    state.companion_controller.inspector_page = .companion;
    for ([_]f32{ 280, 400, 700 }) |width| {
        main_header_rect = .{ .x = 260, .y = 0, .w = 600, .h = 56 };
        inspector_body = .{ .x = 800, .y = 72, .w = width, .h = 700 };
        panel.open = true;
        const geometry = mainViewGeometry(&state).?;
        try std.testing.expectEqual(main_header_rect.x, geometry.header.x);
        try std.testing.expectEqual(main_header_rect.w, geometry.header.w);
        try std.testing.expectEqual(inspector_body.x, geometry.right_panel.x);
        try std.testing.expectEqual(inspector_body.w, geometry.right_panel.w);
        try std.testing.expect(geometry.tab_body.y >= inspector_body.y);
        try std.testing.expectEqual(@as(f32, 0), paneTopReserve(&state, inspector_body));
        try std.testing.expectEqual(@as(f32, 0), paneReserve(&state, inspector_body));
        try std.testing.expect(!floatingDockVisible(&state));
        state.companion_controller.full_tab = .memory;
        memory_panel.editorFor(state.companion_controller.memory_file).focused = true;
        memory_panel.editorFor(state.companion_controller.memory_file).dragging = true;
        panel.open = false;
        // Closing the inspector hides the tab body and releases memory focus,
        // while keeping the single 56px center header (Juniper ▾ + ⋯) visible.
        const closed_geometry = mainViewGeometry(&state).?;
        try std.testing.expect(closed_geometry.header.w > 0);
        try std.testing.expectEqual(@as(f32, 0), closed_geometry.right_panel.w);
        var hidden_key: palette.event.KeyEvent = .{ .key = .@"return" };
        try std.testing.expect(!handleInspectorKeyDown(&state, &hidden_key));
        try std.testing.expect(!handleInspectorTextInput(&state, "hidden"));
        try std.testing.expect(!memory_panel.editorFor(state.companion_controller.memory_file).focused and !memory_panel.editorFor(state.companion_controller.memory_file).dragging);
    }
}

test "main view keyboard: F6 enters, Tab moves between header pills and tabs, Escape leaves" {
    const allocator = std.testing.allocator;
    theme.applyTheme(1.0);
    var state: runtime.AppState = undefined;
    try testState(allocator, &state);
    defer deinitTestState(allocator, &state);
    openTestPanel(&state, 2000.0, 900.0);
    state.companion_controller.expanded = true;
    state.companion_controller.frame_width = 2000.0;
    state.companion_controller.frame_height = 900.0;
    registerHits(&state, computeGeometry(&state, 2000.0, 900.0));
    const companion = &state.companion_controller;
    try std.testing.expect(companion.main_stop_count >= 2);
    const typed: palette.event.KeyEvent = .{ .key = .character, .codepoint = 'x' };
    try std.testing.expect(!handleMainViewKeyDown(&state, &typed));
    const f6: palette.event.KeyEvent = .{ .key = .f6 };
    try std.testing.expect(handleMainViewKeyDown(&state, &f6));
    // Header is just "⋯" now (R3); then the tab strip.
    try std.testing.expectEqual(controller.HitAction.full_more, companion.main_focus.?.action);
    const tab: palette.event.KeyEvent = .{ .key = .tab };
    try std.testing.expect(handleMainViewKeyDown(&state, &tab));
    try std.testing.expectEqual(controller.HitAction.full_tab, companion.main_focus.?.action);
    const escape: palette.event.KeyEvent = .{ .key = .escape };
    try std.testing.expect(handleMainViewKeyDown(&state, &escape));
    try std.testing.expect(companion.main_focus == null);
}

test "R9 rules tab: rules and commitments render as hits and stops, the editor saves, unsupported hides the tab" {
    const rules_store = @import("../state/companion_rules.zig");
    const storage_mod = @import("../state/storage.zig");
    const allocator = std.testing.allocator;
    theme.applyTheme(1.0);
    var state: runtime.AppState = undefined;
    try testState(allocator, &state);
    defer deinitTestState(allocator, &state);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPath(std.testing.io, &path_buf);
    var storage = try storage_mod.Storage.initWithPrefPath(allocator, path_buf[0..path_len]);
    defer storage.deinit();
    state.storage = &storage;
    rules_store.reset();
    defer rules_store.reset();
    defer rules_panel.reset(allocator);
    rules_store.captureRequests(true);
    _ = rules_store.tick("", "cmp_j", true, 0);
    rules_store.applyRulesJson(
        \\{"rules":[{"id":"rule_1","scope":"workspace","workspace_id":"companion-ui","text":"Manual checks only, no watch or crew link","manual_only":true,"no_link":true,"source":{"thread_id":"t_gone"},"created_by":"companion","created_at_ms":1},
        \\{"id":"rule_2","scope":"global","text":"Keep replies short","created_by":"user"}]}
    );
    rules_store.applyCommitmentsJson(
        \\{"commitments":[{"id":"cmt_1","text":"Send the Android release update","status":"open","workspace_id":"companion-ui","created_at_ms":1},
        \\{"id":"cmt_2","text":"Old promise","status":"done","resolved_at_ms":2}]}
    );
    openTestPanel(&state, 2000.0, 900.0);
    const companion = &state.companion_controller;
    companion.expanded = true;
    companion.full_tab = .rules;
    registerHits(&state, computeGeometry(&state, 2000.0, 900.0));
    // "+ Add rule", Edit + Delete per rule, Done + Drop, "1 resolved"; the
    // source chat is not loaded, so it is plain text, not a link.
    try std.testing.expectEqual(@as(usize, 8), countHits(&state, .rule_control));
    var rule_stops: usize = 0;
    for (companion.main_stops[0..companion.main_stop_count]) |stop| {
        if (stop.action == .rule_control) rule_stops += 1;
    }
    try std.testing.expectEqual(@as(usize, 8), rule_stops);
    render(&state, 2000.0, 900.0);
    const batch = &state.palette_overlay_batch;
    for ([_][]const u8{ "RULES", "Companion UI", "Manual checks only", "Manual only", "No Crew link", "Everywhere", "Keep replies short", "from your message", "added by you", "COMMITMENTS", "Send the Android release update", "1 resolved", "Delete" }) |needle| {
        if (!batchHasText(batch, needle)) {
            std.debug.print("missing text: {s}\n", .{needle});
            return error.TestExpectedEqual;
        }
    }
    try std.testing.expect(!batchHasText(batch, "Old promise"));

    // Add rule: the field takes typing; Enter saves through companion.rule.upsert.
    rules_panel.activate(&state, .rule_control, rules_panel.code(.add, 0));
    try std.testing.expect(inspectorWantsTextInput(&state));
    try std.testing.expect(handleInspectorTextInput(&state, "Ask before pushing"));
    const enter: palette.event.KeyEvent = .{ .key = .@"return" };
    try std.testing.expect(handleInspectorKeyDown(&state, &enter));
    try std.testing.expect(!inspectorWantsTextInput(&state));
    // Delete arms first, then deletes; Done resolves the commitment.
    rules_panel.activate(&state, .rule_control, rules_panel.code(.delete, 1));
    rules_panel.activate(&state, .rule_control, rules_panel.code(.delete, 1));
    rules_panel.activate(&state, .rule_control, rules_panel.code(.done, 0));
    const sent = rules_store.capturedRequests();
    try std.testing.expectEqual(@as(usize, 3), sent.len);
    try std.testing.expectEqual(rules_store.JobKind.rule_upsert, sent[0].kind);
    try std.testing.expect(std.mem.indexOf(u8, sent[0].paramsJson(), "\"text\":\"Ask before pushing\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, sent[0].paramsJson(), "\"scope\":\"global\"") != null);
    try std.testing.expectEqual(rules_store.JobKind.rule_delete, sent[1].kind);
    try std.testing.expect(std.mem.indexOf(u8, sent[1].paramsJson(), "rule_2") != null);
    try std.testing.expectEqual(rules_store.JobKind.commitment_update, sent[2].kind);

    // Edit opens the editor in place with the scope as one keyboard stop.
    rules_panel.activate(&state, .rule_control, rules_panel.code(.edit, 0));
    registerHits(&state, computeGeometry(&state, 2000.0, 900.0));
    try std.testing.expectEqual(@as(usize, 1), countHits(&state, .rule_field));
    var scope_stops: usize = 0;
    for (companion.main_stops[0..companion.main_stop_count]) |stop| {
        if (stop.action == .rule_scope) scope_stops += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), scope_stops);
    try std.testing.expect(countHits(&state, .rule_scope) >= 2);
    const escape: palette.event.KeyEvent = .{ .key = .escape };
    try std.testing.expect(handleInspectorKeyDown(&state, &escape));
    registerHits(&state, computeGeometry(&state, 2000.0, 900.0));
    try std.testing.expectEqual(@as(usize, 0), countHits(&state, .rule_field));

    // A chat-scoped rule: "A chat…" (the last scope) shows the picker, crew
    // chats first; the search filters, Enter picks, Save sends both ids.
    _ = companion.crew[0].workspace_id.set("companion-ui");
    _ = companion.crew[0].thread_id.set("t_crew");
    companion.crew[0].title.set("Release checks");
    companion.crew_count = 1;
    rules_panel.activate(&state, .rule_control, rules_panel.code(.add, 0));
    try std.testing.expect(handleInspectorTextInput(&state, "No watch on releases"));
    rules_panel.moveScope(&state, false);
    registerHits(&state, computeGeometry(&state, 2000.0, 900.0));
    try std.testing.expectEqual(@as(usize, 2), countHits(&state, .rule_field));
    try std.testing.expect(countHits(&state, .rule_pick) >= 1);
    var pick_stops: usize = 0;
    for (companion.main_stops[0..companion.main_stop_count]) |stop| {
        if (stop.action == .rule_pick) pick_stops += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), pick_stops);
    // Saving before a chat is chosen is refused.
    rules_panel.activate(&state, .rule_control, rules_panel.code(.save, 0));
    try std.testing.expectEqual(@as(usize, 3), rules_store.capturedRequests().len);
    rules_panel.activate(&state, .rule_field, 1);
    try std.testing.expect(inspectorWantsTextInput(&state));
    try std.testing.expect(handleInspectorTextInput(&state, "release"));
    var found: [rules_panel.MAX_PICKS]rules_panel.Pick = undefined;
    try std.testing.expectEqual(@as(usize, 1), rules_panel.picks(&state, &found));
    try std.testing.expect(found[0].crew);
    try std.testing.expect(handleInspectorKeyDown(&state, &enter));
    rules_panel.activate(&state, .rule_control, rules_panel.code(.save, 0));
    const chat_sent = rules_store.capturedRequests();
    try std.testing.expectEqual(@as(usize, 4), chat_sent.len);
    for ([_][]const u8{ "\"scope\":\"thread\"", "\"workspace_id\":\"companion-ui\"", "\"thread_id\":\"t_crew\"", "No watch on releases" }) |needle| {
        try std.testing.expect(std.mem.indexOf(u8, chat_sent[3].paramsJson(), needle) != null);
    }

    // A removed rule keeps its name: from the row's result (newer daemons),
    // else from the rules seen earlier (rule_2 left the list above).
    const named = rules_store.parseToolRow(true, "verde · remove_rule", "{\"id\":\"rule_9\"}\n{\"deleted\":true,\"removed\":{\"id\":\"rule_9\",\"scope\":\"workspace\",\"workspace_id\":\"ws_gone\",\"text\":\"Ask first\",\"scope_label\":\"Old project\"}}", false).?;
    try std.testing.expectEqualStrings("📌 Rule removed · Old project — Ask first", rules_panel.chipLabel(&state, named, 13.0, 4000.0));
    const remembered = rules_store.parseToolRow(true, "verde · remove_rule", "{\"id\":\"rule_2\"}\n{\"deleted\":true}", false).?;
    try std.testing.expectEqualStrings("📌 Rule removed · Everywhere — Keep replies short", rules_panel.chipLabel(&state, remembered, 13.0, 4000.0));

    // A daemon without the methods: the tab disappears and the view moves off it.
    rules_store.setSupportForTest(.unsupported, .unsupported);
    try std.testing.expectEqual(@as(f32, 0.0), fullTabRects(&state, computeGeometry(&state, 2000.0, 900.0).right_panel, 1.0)[@backingInt(controller.FullTab.rules)].w);
    companion.full_tab = .needs_you;
    registerHits(&state, computeGeometry(&state, 2000.0, 900.0));
    try std.testing.expectEqual(FULL_TAB_COUNT - 1, countHits(&state, .full_tab));
}

test "create sheet Home machine selector covers single-host, two isolated hosts, disconnect preservation, and keyboard nav" {
    const allocator = std.testing.allocator;
    theme.applyTheme(1.0);
    var state: runtime.AppState = undefined;
    try testState(allocator, &state);
    defer deinitTestState(allocator, &state);
    defer resetNameField(allocator);

    state.companion_controller.show();
    state.companion_controller.settleTransition();
    state.companion_controller.frame_width = 1360.0;
    state.companion_controller.frame_height = 860.0;

    // 1. Single-host path: shows single eligible Home machine by name without a multi-host selector stop.
    state.companion_roster.setLocalIdentity("rt-lightning", "Lightning");
    openCreateSheet(&state);
    const geometry = computeGeometry(&state, 1360.0, 860.0);
    registerHits(&state, geometry);
    state.palette_overlay_batch.clear();
    render(&state, 1360.0, 860.0);
    try std.testing.expect(batchHasText(&state.palette_overlay_batch, "Home machine: Lightning"));
    try std.testing.expectEqual(@as(usize, 0), countHits(&state, .sheet_home));

    // 2. Add a second isolated daemon ("Richetech") with 0 companions and distinct provider/model catalog.
    try state.companion_roster.applyRemoteHostList(
        allocator,
        "prof-richetech",
        "rt-richetech",
        "Richetech",
        true,
        \\{"revision":1,"active_id":"","companions":[]}
        ,
    );
    const cat = &state.remote_companion_sync.create_catalog;
    cat.resetFor("prof-richetech");
    cat.providers[0].id.set("claude");
    cat.providers[0].label.set("Claude");
    cat.provider_count = 1;
    cat.models[0].provider.set("claude");
    cat.models[0].id.set("claude-sonnet-4-5");
    cat.models[0].label.set("Claude Sonnet 4.5");
    cat.model_count = 1;
    cat.loading = false;
    cat.loaded = true;

    // Re-open create sheet with both homes present: .sheet_home is the first keyboard Tab stop!
    openCreateSheet(&state);
    registerHits(&state, geometry);
    const sheet = &state.companion_controller.sheet;
    try std.testing.expect(sheet.stop_count >= 2);
    try std.testing.expectEqual(controller.HitAction.sheet_home, sheet.stops[0].action);
    try std.testing.expectEqual(controller.HitAction.sheet_name_field, sheet.stops[1].action);
    try std.testing.expectEqual(palette.platform.CursorShape.pointer, systemCursorAt(&state, sheet.stops[0].rect.x + 6.0, sheet.stops[0].rect.y + 6.0).?);

    // Keyboard navigation: Shift+Tab from Name moves to .sheet_home with visible focus ring; Right arrow switches to Richetech!
    const shift_tab: palette.event.KeyEvent = .{ .key = .tab, .mod = .{ .shift = true } };
    try std.testing.expect(handleSheetKeyDown(&state, &shift_tab));
    try std.testing.expect(sheet.focus_visible);
    try std.testing.expect(sheet.focusIs(.sheet_home, 0));
    const right_key: palette.event.KeyEvent = .{ .key = .right };
    try std.testing.expect(handleSheetKeyDown(&state, &right_key));
    try std.testing.expectEqualStrings("prof-richetech", state.resolveCompanionCreateHome().host_id.slice());
    try std.testing.expectEqualStrings("Richetech", state.resolveCompanionCreateHome().label.slice());

    // Render top + scrolled body to verify Richetech home chip and bound Claude Sonnet 4.5 model appear.
    state.palette_overlay_batch.clear();
    render(&state, 1360.0, 860.0);
    try std.testing.expect(batchHasText(&state.palette_overlay_batch, "Richetech"));
    registerHits(&state, geometry);
    sheet.scroll_y = sheet.max_scroll;
    state.palette_overlay_batch.clear();
    render(&state, 1360.0, 860.0);
    try std.testing.expect(batchHasText(&state.palette_overlay_batch, "Claude Sonnet 4.5"));
    sheet.scroll_y = 0.0;

    // Type a companion name, then simulate connection loss on Richetech while Lightning stays online.
    try name_field.setText(allocator, "Cedar");
    state.companion_roster.setRemoteHostAvailability("prof-richetech", false);
    const pinned_after_drop = state.resolveCompanionCreateHome();
    try std.testing.expectEqualStrings("prof-richetech", pinned_after_drop.host_id.slice());
    try std.testing.expect(!pinned_after_drop.can_create);
    try std.testing.expect(!state.canSubmitCompanionCreate());
    try std.testing.expectEqualStrings("Cedar", name_field.value());

    // Attempting submit while disconnected preserves form, reports unavailability, and NEVER silently creates on Lightning!
    const local_count_before = state.companion_roster.local_count;
    state.submitCompanionCreate(name_field.value());
    try std.testing.expect(!sheet.submitting);
    try std.testing.expect(sheet.error_text.slice().len > 0);
    try std.testing.expectEqualStrings("Cedar", name_field.value());
    try std.testing.expectEqual(local_count_before, state.companion_roster.local_count);

    // Reconnect Richetech and apply returned companion.create result -> opens Cedar on Richetech with Richetech roster label.
    state.companion_roster.setRemoteHostAvailability("prof-richetech", true);
    const created_id = state.companion_roster.applyRemoteCreatedCompanion(
        allocator,
        "prof-richetech",
        \\{"companion":{"id":"cmp_cedar","name":"Cedar","look":"moss","shape":"cube","color":"auto","scope":"all","autonomy":"steady","provider":"claude","model":"claude-sonnet-4-5","thread_id":"th_cedar","sort_index":0}}
        ,
    );
    try std.testing.expect(created_id != null);
    const active = state.companion_roster.activeConst().?;
    try std.testing.expectEqualStrings("Cedar", active.name.slice());
    try std.testing.expectEqualStrings("prof-richetech", active.hostIdSlice());
    try std.testing.expectEqualStrings("Richetech", active.hostLabelSlice());
}

test "create sheet shows error and retry when remote models fail after harnesses load" {
    const allocator = std.testing.allocator;
    theme.applyTheme(1.0);
    var state: runtime.AppState = undefined;
    try testState(allocator, &state);
    defer deinitTestState(allocator, &state);
    defer resetNameField(allocator);

    state.companion_controller.show();
    state.companion_controller.settleTransition();
    state.companion_controller.frame_width = 1360.0;
    state.companion_controller.frame_height = 860.0;
    state.companion_roster.setLocalIdentity("rt-lightning", "Lightning");
    try state.companion_roster.applyRemoteHostList(
        allocator,
        "prof-richetech",
        "rt-richetech",
        "Richetech",
        true,
        "{\"revision\":1,\"active_id\":\"\",\"companions\":[]}",
    );

    openCreateSheet(&state);
    state.selectCompanionCreateHome("prof-richetech", "Richetech");

    const cat = &state.remote_companion_sync.create_catalog;
    cat.resetFor("prof-richetech");
    cat.providers[0].id.set("claude");
    cat.providers[0].label.set("Claude");
    cat.provider_count = 1;
    cat.loading = false;
    cat.error_message.set("Could not load models from the selected home machine. Try again.");

    const geometry = computeGeometry(&state, 1360.0, 860.0);
    const sheet = &state.companion_controller.sheet;
    registerHits(&state, geometry);
    sheet.scroll_y = sheet.max_scroll;
    registerHits(&state, geometry);
    state.palette_overlay_batch.clear();
    render(&state, 1360.0, 860.0);
    try std.testing.expect(batchHasText(&state.palette_overlay_batch, "Could not load models from the selected home machine. Try again."));
    try std.testing.expect(batchHasText(&state.palette_overlay_batch, "Try again"));
    try std.testing.expectEqual(@as(usize, 1), countHits(&state, .sheet_catalog_retry));

    // OpenCode-only host where the third request fails with error_message.
    cat.resetFor("prof-richetech");
    cat.providers[0].id.set("opencode");
    cat.providers[0].label.set("OpenCode");
    cat.provider_count = 1;
    cat.loading = false;
    cat.error_message.set("Connection to selected home machine was lost. Try again.");
    registerHits(&state, geometry);
    sheet.scroll_y = sheet.max_scroll;
    registerHits(&state, geometry);
    state.palette_overlay_batch.clear();
    render(&state, 1360.0, 860.0);
    try std.testing.expect(batchHasText(&state.palette_overlay_batch, "Connection to selected home machine was lost. Try again."));
    try std.testing.expectEqual(@as(usize, 1), countHits(&state, .sheet_catalog_retry));
}

test "sidecar conversationalTextWithMentions renders clean @Title links without raw URIs" {
    const allocator = std.testing.allocator;
    var state: runtime.AppState = undefined;
    try testState(allocator, &state);
    defer deinitTestState(allocator, &state);

    const parsed = conversationalTextWithMentions(
        &state,
        "Ask @[Moss](companion:cmp_1?workspace_id=verde-companions&local_thread_id=ct_1&host=rt_mac) about @[Fix pins](chat:ws_2/th_9?host=rt_mac) please.",
    );
    try std.testing.expectEqualStrings("Ask @Moss about @Fix pins please.", parsed.text);
    try std.testing.expectEqual(@as(usize, 2), parsed.mention_count);
    try std.testing.expectEqualStrings("@Moss", parsed.text[parsed.mentions[0].start..parsed.mentions[0].end]);
    try std.testing.expectEqualStrings("companion:cmp_1?workspace_id=verde-companions&local_thread_id=ct_1&host=rt_mac", parsed.mentions[0].href);
    try std.testing.expectEqualStrings("@Fix pins", parsed.text[parsed.mentions[1].start..parsed.mentions[1].end]);
    try std.testing.expectEqualStrings("chat:ws_2/th_9?host=rt_mac", parsed.mentions[1].href);
}

test "sidecar crew strip renders active label without em-dashes, toggles popover, supports keyboard and Escape, and collapses when idle" {
    const allocator = std.testing.allocator;
    theme.applyTheme(1.0);
    var state: runtime.AppState = undefined;
    try testState(allocator, &state);
    defer deinitTestState(allocator, &state);
    openTestPanel(&state, 1360.0, 860.0);

    // Idle: crew strip collapses away completely.
    var idle_rows = [_]controller.ChatRow{.{ .attention = .done }};
    _ = idle_rows[0].workspace_id.set("ws");
    _ = idle_rows[0].thread_id.set("done-1");
    idle_rows[0].title.set("Finished task");
    state.companion_controller.setCrew(&idle_rows);
    var geometry = computeGeometry(&state, 1360.0, 860.0);
    try std.testing.expectEqual(@as(f32, 0.0), geometry.crew_strip.h);
    try std.testing.expectEqual(CrewRingState.none, activeCrewRingState(&state));

    // Active: 4 working (3 running + 1 blocked) + 1 needs you -> "4 crews working · 1 needs you".
    const now_ms = platform_runtime.unixTimestampMs();
    var rows: [5]controller.ChatRow = .{
        .{ .attention = .approval, .started_at_ms = now_ms - 70_000 },
        .{ .attention = .running, .started_at_ms = now_ms - 130_000 },
        .{ .attention = .running, .started_at_ms = now_ms - 10_000 },
        .{ .attention = .running, .started_at_ms = now_ms - 20_000 },
        .{ .attention = .blocked, .updated_at_ms = now_ms - 180_000 },
    };
    const titles = [_][]const u8{ "Approve release", "Run desktop tests", "Update docs", "Check logs", "Wait on schema" };
    for (&rows, titles, 0..) |*row, title, idx| {
        var id_buf: [16]u8 = undefined;
        _ = row.workspace_id.set("ws");
        _ = row.thread_id.set(std.fmt.bufPrint(&id_buf, "crew-{d}", .{idx}) catch unreachable);
        row.title.set(title);
        row.provider.set(if (idx % 2 == 0) "claude" else "codex");
    }
    state.companion_controller.setCrew(&rows);
    try std.testing.expectEqual(CrewRingState.needs_you, activeCrewRingState(&state));

    geometry = computeGeometry(&state, 1360.0, 860.0);
    try std.testing.expect(geometry.crew_strip.h > 0.0);
    registerHits(&state, geometry);
    const capsule = crewStripCapsuleRect(&state, geometry.crew_strip);
    try std.testing.expectEqual(palette.platform.CursorShape.pointer, systemCursorAt(&state, capsule.x + 12.0, capsule.y + capsule.h * 0.5).?);

    state.palette_overlay_batch.clear();
    render(&state, 1360.0, 860.0);
    try std.testing.expect(batchHasText(&state.palette_overlay_batch, "4 crews working · 1 needs you"));
    try std.testing.expect(batchHasText(&state.palette_overlay_batch, "+2"));

    // Click hit on capsule routes to `.crew_strip_toggle` and opens the compact expandable crew list.
    const down_res = state.companion_controller.handlePointerButton(capsule.x + 12.0, capsule.y + capsule.h * 0.5, 1, true);
    try std.testing.expect(down_res.consumed);
    try std.testing.expectEqual(controller.HitAction.crew_strip_toggle, down_res.action.?);
    _ = state.companion_controller.handlePointerButton(capsule.x + 12.0, capsule.y + capsule.h * 0.5, 1, false);
    state.companion_controller.crew_strip_open = true;
    registerHits(&state, geometry);

    var elapsed_buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("1:10", crewStripElapsedLabel(&elapsed_buf, &rows[0], now_ms));
    try std.testing.expectEqualStrings("2:10", crewStripElapsedLabel(&elapsed_buf, &rows[1], now_ms));
    try std.testing.expectEqualStrings("3m ago", crewStripElapsedLabel(&elapsed_buf, &rows[4], now_ms));

    state.palette_overlay_batch.clear();
    render(&state, 1360.0, 860.0);
    try std.testing.expect(batchHasText(&state.palette_overlay_batch, "Approve release"));
    try std.testing.expect(batchHasText(&state.palette_overlay_batch, "Needs you"));
    try std.testing.expect(batchHasText(&state.palette_overlay_batch, "Working"));
    try std.testing.expect(batchHasText(&state.palette_overlay_batch, "Blocked"));
    try std.testing.expect(batchHasText(&state.palette_overlay_batch, "3m ago"));

    // Popover rows get pointer cursor and keyboard Up/Down + Escape closes the popover.
    var indices: [CREW_STRIP_POPOVER_MAX_ROWS]usize = undefined;
    const row_count = collectCrewStripRows(&state.companion_controller, &indices);
    const popover = crewStripPopoverRect(&state, geometry, row_count);
    const first_row = crewStripRowRect(popover, 0);
    try std.testing.expectEqual(palette.platform.CursorShape.pointer, systemCursorAt(&state, first_row.x + 12.0, first_row.y + first_row.h * 0.5).?);

    const down_key: palette.event.KeyEvent = .{ .key = .down, .down = true };
    try std.testing.expect(handleMainViewKeyDown(&state, &down_key));
    try std.testing.expect(state.companion_controller.main_focus != null);
    try std.testing.expectEqual(controller.HitAction.crew_open, state.companion_controller.main_focus.?.action);
    try std.testing.expect(state.companion_controller.main_focus_visible);

    const esc_key: palette.event.KeyEvent = .{ .key = .escape, .down = true };
    try std.testing.expect(handleMainViewKeyDown(&state, &esc_key));
    try std.testing.expect(!state.companion_controller.crew_strip_open);
}

test "sidebar and header companion avatar ring uses live crew for active and crew_index for non-active" {
    const allocator = std.testing.allocator;
    theme.applyTheme(1.0);
    var state: runtime.AppState = undefined;
    try testState(allocator, &state);
    defer deinitTestState(allocator, &state);

    try state.companion_roster.applyList(allocator,
        \\{"revision":1,"active_id":"cmp_1","companions":[
        \\  {"id":"cmp_1","name":"Juniper","thread_id":"t1","workspace_id":"verde-companions"},
        \\  {"id":"cmp_2","name":"Otto","thread_id":"t2","workspace_id":"verde-companions"}
        \\]}
    );
    var live_row = [_]controller.ChatRow{.{ .attention = .running }};
    _ = live_row[0].workspace_id.set("ws");
    _ = live_row[0].thread_id.set("c1");
    state.companion_controller.setCrew(&live_row);
    state.companion_controller.crew_index[0].companion_id.set("cmp_2");
    state.companion_controller.crew_index[0].attention = .approval;
    state.companion_controller.crew_index_count = 1;

    try std.testing.expectEqual(CrewRingState.working, sidebarCrewRingState(&state, 0));
    try std.testing.expectEqual(CrewRingState.needs_you, sidebarCrewRingState(&state, 1));

    // Reduced motion keeps working ring static without requesting pulse animation.
    state.app_config.reduced_motion.companion = true;
    state.sidebar_pulse_animating = false;
    state.palette_overlay_batch.clear();
    drawSidebarAvatarRing(&state, 0, .{ .x = 10.0, .y = 10.0, .w = 22.0, .h = 22.0 }, .{ .x = 0.0, .y = 0.0, .w = 200.0, .h = 200.0 });
    try std.testing.expect(!state.sidebar_pulse_animating);
    try std.testing.expect(state.palette_overlay_batch.commands.items.len > 0);

    // Without reduced motion, working ring enables the breathing pulse animation.
    state.app_config.reduced_motion.companion = false;
    state.sidebar_pulse_animating = false;
    drawSidebarAvatarRing(&state, 0, .{ .x = 10.0, .y = 10.0, .w = 22.0, .h = 22.0 }, .{ .x = 0.0, .y = 0.0, .w = 200.0, .h = 200.0 });
    try std.testing.expect(state.sidebar_pulse_animating);
}

test "crew exchange: one line in the side panel, a button that leaves the scroll where it is" {
    const allocator = std.testing.allocator;
    theme.applyTheme(1.0);
    var state: runtime.AppState = undefined;
    try testState(allocator, &state);
    defer deinitTestState(allocator, &state);
    state.expanded_cards = .init(allocator);
    defer state.expanded_cards.deinit();
    state.expanded_cards_revision = 0;
    openTestPanel(&state, 1360.0, 860.0);
    var frame: controller.Frame = .{ .has_thread = true };
    _ = frame.setOwner("companion-ui", "chat-1");
    var line: controller.ActivityItem = .{ .kind = .exchange, .sequence = 0, .exchange = 7 };
    line.author.set("Juniper \u{2192} Connections crew");
    line.body.set("14:05");
    frame.appendActivity(line);
    state.companion_controller.setFrame(frame);
    render(&state, 1360.0, 860.0);
    const batch = &state.palette_overlay_batch;
    try std.testing.expect(batchHasText(batch, "Juniper \u{2192} Connections crew"));
    try std.testing.expect(batchHasText(batch, "14:05"));
    registerHits(&state, computeGeometry(&state, 1360.0, 860.0));
    const companion = &state.companion_controller;
    try std.testing.expectEqual(@as(usize, 1), countHits(&state, .exchange));
    for (companion.main_stops[0..companion.main_stop_count]) |stop| {
        if (stop.action != .exchange) continue;
        try std.testing.expectEqual(@as(?palette.platform.CursorShape, .pointer), systemCursorAt(&state, stop.rect.x + 6.0, stop.rect.y + 6.0));
        break;
    } else return error.TestExpectedKeyboardStop;
    toggleExchangeItem(&state, 0);
    try std.testing.expect(crew_exchange.isOpen(&state, 7));

    // Its rows say who wrote them; the reader stays at the line.
    var reply: controller.ActivityItem = .{ .kind = .assistant, .sequence = 0, .order = 2, .exchange = 7 };
    reply.author.set("Connections crew");
    var long: [300]u8 = undefined;
    for (&long, 0..) |*byte, index| byte.* = "word\n"[index % 5];
    reply.body.set(&long);
    frame.appendActivity(reply);
    companion.setFrame(frame);
    render(&state, 1360.0, 860.0);
    try std.testing.expect(batchHasText(batch, "Connections crew"));
    try std.testing.expectEqual(@as(f32, 0.0), companion.conversation_scroll_y);
    toggleExchangeItem(&state, 0);
    try std.testing.expect(!crew_exchange.isOpen(&state, 7));
}

test "opened skills are chips in the side panel: folded tools keep them, and a click keeps unsaved text" {
    const allocator = std.testing.allocator;
    theme.applyTheme(1.0);
    var state: runtime.AppState = undefined;
    try testState(allocator, &state);
    defer deinitTestState(allocator, &state);
    defer skill_store.reset();
    defer skills_panel.reset(allocator);
    openTestPanel(&state, 1360.0, 860.0);
    const names = [_][]const u8{ "deploy", "a-skill-name-much-too-long-for-the-narrow-side-panel-of-a-companion-to-show-in-one-line-of-text", "secret" };
    const opens = [_]skill_uses.Open{ .companion, .file, .none };
    var frame: controller.Frame = .{ .has_thread = true, .working = true };
    _ = frame.setOwner("companion-ui", "chat-1");
    var tool: controller.ActivityItem = .{ .kind = .tool, .status = .completed, .sequence = PENDING_SEQUENCE };
    tool.author.set("Read");
    tool.body.set("folded-away.md");
    frame.appendActivity(tool);
    for (names, opens, 1..) |name, kind, order| {
        var item: controller.ActivityItem = .{ .kind = .skill, .sequence = PENDING_SEQUENCE, .order = @intCast(order), .skill = .{ .open = kind } };
        item.author.set(name);
        item.skill.tool_call_id.set("c1");
        item.skill.companion_id.set("cmp_a");
        frame.appendActivity(item);
    }
    state.companion_controller.setFrame(frame);
    render(&state, 1360.0, 860.0);
    const batch = &state.palette_overlay_batch;
    try std.testing.expect(batchHasText(batch, "🧩 Using skill: deploy"));
    try std.testing.expect(batchHasText(batch, "🧩 Using skill: secret"));
    try std.testing.expect(batchHasText(batch, "🧩 Using skill: a-skill-name"));
    try std.testing.expect(!batchHasText(batch, "one-line-of-text"));
    try std.testing.expect(!batchHasText(batch, "folded-away.md"));

    // Two buttons with a hand cursor and a keyboard stop; the third is text.
    registerHits(&state, computeGeometry(&state, 1360.0, 860.0));
    const companion = &state.companion_controller;
    try std.testing.expectEqual(@as(usize, 2), countHits(&state, .skill_use));
    var stops: usize = 0;
    for (companion.main_stops[0..companion.main_stop_count]) |stop| {
        if (stop.action != .skill_use) continue;
        stops += 1;
        try std.testing.expectEqual(@as(?palette.platform.CursorShape, .pointer), systemCursorAt(&state, stop.rect.x + 6.0, stop.rect.y + 6.0));
        try std.testing.expect(stop.rect.x + stop.rect.w <= 1360.0);
    }
    try std.testing.expectEqual(@as(usize, 2), stops);

    // Another skill asked for while one has unsaved text: that text is kept
    // and comes back with its skill.
    try openSkillsTab(allocator, &state);
    try openTestSkill(&state, "one");
    try pressSkillControl(&state, .edit);
    try std.testing.expect(handleInspectorTextInput(&state, "my "));
    skills_panel.requestOpen(&state, 0, "deploy");
    skillsFrame(&state);
    try std.testing.expectEqualStrings("my one", skills_panel.editorText());
    skills_panel.requestOpen(&state, 0, "odd");
    skillsFrame(&state);
    try std.testing.expectEqual(skill_store.Kind.read, skill_store.lastRequest().?.kind);
    try std.testing.expectEqualStrings("{\"id\":\"cmp_a\",\"name\":\"odd\"}", skill_store.lastRequest().?.params_json);
    skill_store.deliver("{\"result\":{\"name\":\"odd\",\"path\":\"p\",\"content\":\"odd text\",\"fingerprint\":\"g1\"}}");
    skillsFrame(&state);
    try std.testing.expectEqualStrings("odd text", skills_panel.editorText());
    skills_panel.requestOpen(&state, 0, "deploy");
    skillsFrame(&state);
    try deliverSkill("one", "f1");
    skillsFrame(&state);
    try std.testing.expectEqualStrings("my one", skills_panel.editorText());
    try std.testing.expect(skills_panel.isEditing());
}

test "files tab opens rows from the keyboard, asks for more at the end, and reports empty and old daemons" {
    const files_store = @import("../state/companion_files.zig");
    const allocator = std.testing.allocator;
    theme.applyTheme(1.0);
    var state: runtime.AppState = undefined;
    try testState(allocator, &state);
    defer deinitTestState(allocator, &state);
    var storage: @typeInfo(@TypeOf(state.storage)).pointer.child = undefined;
    storage.pref_path = "/nowhere";
    state.storage = &storage;
    state.media_previews = .{};
    defer state.media_previews.deinit();
    state.modal_image_path = null;
    defer files_store.reset();
    defer files_panel.reset();
    defer daemon_features.resetForTesting();
    _ = daemon_features.publish(.{ .known = true, .store = true, .companion_files = true });
    addTestCompanion(&state, 0, "cmp_a", "Juniper");
    openTestPanel(&state, 2000.0, 900.0);
    const companion = &state.companion_controller;
    companion.identity.name.set("Juniper");
    companion.expanded = true;
    companion.full_tab = .files;
    files_panel.reset();
    files_store.reset();
    files_store.captureRequests();
    const frame = struct {
        fn run(app: *runtime.AppState) void {
            files_panel.tick(app, inspectorTabShown(app, .files));
            registerHits(app, computeGeometry(app, 2000.0, 900.0));
            app.palette_overlay_batch.clear();
            render(app, 2000.0, 900.0);
        }
    }.run;
    frame(&state);
    // Nothing to show on this page (a file that is not here): the next is read.
    files_store.deliver("{\"result\":{\"files\":[{\"key\":\"/nowhere/x.md\",\"kind\":\"path\",\"name\":\"x.md\",\"path\":\"/nowhere/x.md\",\"state\":\"elsewhere\"}],\"next_cursor\":\"c1\"}}");
    frame(&state);
    try std.testing.expect(std.mem.indexOf(u8, files_store.lastRequest().?, "\"cursor\":\"c1\"") != null);
    files_store.deliver(
        \\{"result":{"files":[{"key":"/p/notes.md","kind":"path","name":"notes.md","path":"/p/notes.md","size":2048,"shared_by":"companion","earlier":true,"state":"available"},
        \\{"key":"/p/gone.md","kind":"path","name":"gone.md","path":"/p/gone.md","shared_by":"user","state":"missing"},
        \\{"key":"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb","kind":"image","name":"image.png","path":"","mime":"image/png","shared_by":"user","state":"available"}],"next_cursor":null}}
    );
    frame(&state);
    try expectSkillsText(&state, "Juniper · MD · 2.0 KB");
    try expectSkillsText(&state, "You · No longer available");
    try std.testing.expectEqual(@as(usize, 2), countHits(&state, .shared_file_row));
    companion.main_focus = for (companion.main_stops[0..companion.main_stop_count]) |stop| {
        if (stop.action == .shared_file_row) break stop;
    } else return error.TestStopMissing;
    const down: palette.event.KeyEvent = .{ .key = .down };
    const enter: palette.event.KeyEvent = .{ .key = .@"return" };
    // Past the missing one, which opens nothing.
    try std.testing.expect(handleMainViewKeyDown(&state, &down));
    try std.testing.expectEqual(@as(usize, 2), companion.main_focus.?.index);
    try std.testing.expect(handleMainViewKeyDown(&state, &enter));
    try std.testing.expectEqualStrings("verde-attachment:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb", state.modal_image_path.?);
    allocator.free(state.modal_image_path.?);
    state.modal_image_path = null;

    files_panel.activate(&state, .shared_file_filter, 1);
    frame(&state);
    files_store.deliver("{\"result\":{\"files\":[],\"next_cursor\":null}}");
    frame(&state);
    try expectSkillsText(&state, "Nothing from Juniper yet");
    _ = daemon_features.publish(.{ .known = true, .store = true });
    frame(&state);
    try expectSkillsText(&state, "Update Verde on this machine to see shared files.");
}

test "expanded schedule detail divider stays clipped to the list viewport" {
    const allocator = std.testing.allocator;
    theme.applyTheme(1.0);
    var state: runtime.AppState = undefined;
    try testState(allocator, &state);
    defer deinitTestState(allocator, &state);

    const clip: palette.Rect = .{ .x = 20.0, .y = 100.0, .w = 300.0, .h = 200.0 };
    const scrolled_above: palette.Rect = .{ .x = 20.0, .y = 70.0, .w = 300.0, .h = 80.0 };
    state.palette_overlay_batch.clear();
    renderScheduleDetail(&state, scrolled_above, clip);
    for (state.palette_overlay_batch.commands.items) |command| {
        try std.testing.expect(command.rect.y >= clip.y);
        try std.testing.expect(command.rect.y + command.rect.h <= clip.y + clip.h);
    }

    const inside: palette.Rect = .{ .x = 20.0, .y = 140.0, .w = 300.0, .h = 80.0 };
    state.palette_overlay_batch.clear();
    renderScheduleDetail(&state, inside, clip);
    try std.testing.expect(state.palette_overlay_batch.commands.items.len >= 1);
    const divider = state.palette_overlay_batch.commands.items[0].rect;
    try std.testing.expect(divider.y >= clip.y and divider.y + divider.h <= clip.y + clip.h);
}

test "routines list starts below laid-out multi-line routine proposal cards" {
    const allocator = std.testing.allocator;
    theme.applyTheme(1.0);
    var state: runtime.AppState = undefined;
    try testState(allocator, &state);
    defer deinitTestState(allocator, &state);

    const companion = &state.companion_controller;
    companion.cards[0] = .{ .kind = .routine_proposal };
    companion.cards[0].title.set("Morning CI check");
    companion.cards[0].summary.set("Run every weekday morning at 09:00 across all open workspaces and summarize any failing tests or blocked pull requests.");
    companion.card_count = 1;

    const tab_body: palette.Rect = .{ .x = 20.0, .y = 60.0, .w = 280.0, .h = 500.0 };
    var layout: FullTabLayout = .{};
    const end_y = layoutCards(&state, &layout, tab_body, tab_body.y, proposalCard);
    const list_rect = routinesListRect(&state, tab_body, companionScale());
    try std.testing.expect(layout.card_rects[0].h > 104.0);
    try std.testing.expect(list_rect.y >= layout.card_rects[0].y + layout.card_rects[0].h);
    try std.testing.expect(list_rect.y >= end_y);
}

test "view details buttons render as secondary controls on needs-you cards" {
    try std.testing.expect(!isPrimaryCardButton(0, "View details"));
    try std.testing.expect(isPrimaryCardButton(0, "Approve"));
    try std.testing.expect(isPrimaryCardButton(0, "Allow once"));
    try std.testing.expect(!isPrimaryCardButton(1, "Deny"));
    try std.testing.expect(!isPrimaryCardButton(1, "Dismiss"));
    try std.testing.expect(!isPrimaryCardButton(2, "View details"));
}

test "create sheet name field wants platform text input, edits cleanly, and preserves typed name on redraw" {
    const allocator = std.testing.allocator;
    theme.applyTheme(1.0);
    var state: runtime.AppState = undefined;
    try testState(allocator, &state);
    defer deinitTestState(allocator, &state);
    defer resetNameField(allocator);

    state.companion_controller.show();
    state.companion_controller.settleTransition();
    state.companion_controller.frame_width = 1360.0;
    state.companion_controller.frame_height = 860.0;

    try std.testing.expect(!sheetWantsTextInput(&state));
    openCreateSheet(&state);
    try std.testing.expect(sheetWantsTextInput(&state));
    try std.testing.expect(!inspectorFieldsVisible(&state));
    try std.testing.expect(!inspectorWantsTextInput(&state));

    // Typing, cursor movement, selection, deletion, and replacement work directly.
    try std.testing.expect(handleSheetTextInput(&state, "Solstice"));
    try std.testing.expectEqualStrings("Solstice", name_field.value());
    const left: palette.event.KeyEvent = .{ .key = .left };
    try std.testing.expect(handleSheetKeyDown(&state, &left));
    try std.testing.expect(handleSheetKeyDown(&state, &left));
    const shift_right: palette.event.KeyEvent = .{ .key = .right, .mod = .{ .shift = true } };
    try std.testing.expect(handleSheetKeyDown(&state, &shift_right));
    try std.testing.expect(handleSheetKeyDown(&state, &shift_right));
    const backspace: palette.event.KeyEvent = .{ .key = .backspace };
    try std.testing.expect(handleSheetKeyDown(&state, &backspace));
    try std.testing.expectEqualStrings("Solsti", name_field.value());
    try std.testing.expect(handleSheetTextInput(&state, "ce"));
    try std.testing.expectEqualStrings("Solstice", name_field.value());

    // Redraws, hit refreshes, and changing appearance/autonomy never overwrite manual entry.
    const geometry = computeGeometry(&state, 1360.0, 860.0);
    registerHits(&state, geometry);
    state.palette_overlay_batch.clear();
    render(&state, 1360.0, 860.0);
    try std.testing.expect(batchHasText(&state.palette_overlay_batch, "Meet Solstice →"));
    try std.testing.expectEqualStrings("Solstice", name_field.value());

    activateSheetControl(&state, .sheet_look, 1);
    activateSheetControl(&state, .sheet_autonomy, 2);
    reconcileSheets(&state);
    registerHits(&state, geometry);
    state.palette_overlay_batch.clear();
    render(&state, 1360.0, 860.0);
    try std.testing.expectEqualStrings("Solstice", name_field.value());
    try std.testing.expect(batchHasText(&state.palette_overlay_batch, "Meet Solstice →"));

    // Tabbing away stops platform text input; clicking back in re-enables it.
    const tab: palette.event.KeyEvent = .{ .key = .tab };
    try std.testing.expect(handleSheetKeyDown(&state, &tab));
    try std.testing.expect(!sheetWantsTextInput(&state));
    const name_rect = state.companion_controller.sheet.stops[0].rect;
    handleSheetPress(&state, name_rect.x + 8.0, .sheet_name_field, 0, 1);
    try std.testing.expect(sheetWantsTextInput(&state));
    try std.testing.expect(ownsPointerRelease(&state, 1));
    try std.testing.expect(handleMouseButton(&state, 4.0, 4.0, 1, false, 1));
    try std.testing.expect(!name_dragging);

    // Explicit Suggest rerolls the name only when requested.
    activateSheetControl(&state, .sheet_name_suggest, 0);
    try std.testing.expect(name_field.value().len > 0);
    try std.testing.expect(name_field.selection() != null);

    // Clicking outside the sheet drops focus and text input.
    try std.testing.expect(!handleMouseButton(&state, 4.0, 4.0, 1, true, 1));
    try std.testing.expect(!sheetWantsTextInput(&state));
}

test "name suggestion pool has hundreds of unique tasteful names and shuffles without repeats" {
    try std.testing.expect(NAME_SUGGESTIONS.len >= 300);
    for (NAME_SUGGESTIONS, 0..) |name, i| {
        try std.testing.expect(name.len > 0 and name.len <= companion_roster.NAME_CAPACITY);
        try std.testing.expectEqualStrings(name, companion_roster.cleanName(name));
        for (NAME_SUGGESTIONS[i + 1 ..]) |other| {
            try std.testing.expect(!std.ascii.eqlIgnoreCase(name, other));
        }
    }
    const originals = [_][]const u8{ "Juniper", "Otto", "Kai", "Pip", "Nova", "Basil", "Fern", "Milo", "Sage", "Hazel", "Indigo", "Rook" };
    for (originals) |orig| {
        var found = false;
        for (NAME_SUGGESTIONS) |candidate| {
            if (std.mem.eql(u8, orig, candidate)) {
                found = true;
                break;
            }
        }
        try std.testing.expect(found);
    }

    // Full cycle yields every name once with zero repeats before reshuffling.
    var roster: companion_roster = .{};
    var deck: NameSuggestionDeck = .{};
    deck.resetWithSeed(0x1234_5678_9abc_def0);
    var seen: [NAME_SUGGESTIONS.len]bool = @splat(false);
    var first_cycle_last: []const u8 = "";
    for (0..NAME_SUGGESTIONS.len) |_| {
        const picked = deck.nextForRoster(&roster);
        var idx: ?usize = null;
        for (NAME_SUGGESTIONS, 0..) |candidate, i| {
            if (std.mem.eql(u8, candidate, picked)) {
                idx = i;
                break;
            }
        }
        try std.testing.expect(idx != null);
        try std.testing.expect(!seen[idx.?]);
        seen[idx.?] = true;
        first_cycle_last = picked;
    }
    // Next pick starts a fresh shuffled cycle and avoids immediate repeat.
    const second_cycle_first = deck.nextForRoster(&roster);
    try std.testing.expect(!std.mem.eql(u8, first_cycle_last, second_cycle_first));

    // Existing companion names are skipped across the entire cycle.
    roster.entries[0].name.set("Juniper");
    roster.entries[1].name.set("otto");
    roster.entries[2].name.set("Wren");
    roster.count = 3;
    deck.resetWithSeed(0xfedc_ba98_7654_3210);
    for (0..NAME_SUGGESTIONS.len - 3) |_| {
        const picked = deck.nextForRoster(&roster);
        try std.testing.expect(!std.ascii.eqlIgnoreCase(picked, "Juniper"));
        try std.testing.expect(!std.ascii.eqlIgnoreCase(picked, "Otto"));
        try std.testing.expect(!std.ascii.eqlIgnoreCase(picked, "Wren"));
    }

    // Fresh dialogs produce varied first suggestions and orderings.
    var deck_a: NameSuggestionDeck = .{};
    var deck_b: NameSuggestionDeck = .{};
    deck_a.resetWithSeed(101);
    deck_b.resetWithSeed(202);
    var differs = false;
    for (0..16) |i| {
        if (deck_a.order[i] != deck_b.order[i]) {
            differs = true;
            break;
        }
    }
    try std.testing.expect(differs);
}
