import SwiftUI
import UIKit

/*
 * The Companion docked into a screen's top bar. The floating bubble stays on the top-level lists
 * (Home, Workspaces, Hosts); every pushed screen shows this 40-point avatar instead, so the bubble
 * never covers a transcript, a diff or an approval. Same actions as the bubble: tap opens the
 * Companion, a double tap starts Live (a tap ends it), touch and hold talks.
 */

/// What the header avatar needs from the root view. Nil while the bubble is off (hidden, a
/// docked companion pane on wide windows, or no companion on this host).
struct CompanionHeaderEntry {
    let model: CompanionModel
    let voice: CompanionVoice
    let live: LiveVoice
    let open: () -> Void
    let settings: () -> Void
    var roster: UnifiedCompanionRoster = .empty
    var sidebarDisplay: SidebarCompanionDisplay? = nil
    var shortcuts = CompanionShortcuts()
    var openShortcut: (CompanionIdentity) -> Void = { _ in }
    var openRoster: () -> Void = {}
    var openCompanion: ((_ hostID: String, _ companionID: String) -> Void)? = nil
    var newCompanion: (() -> Void)? = nil
    var canAddCompanion: Bool = true
}

private struct CompanionEntryKey: EnvironmentKey { static let defaultValue: CompanionHeaderEntry? = nil }

extension EnvironmentValues {
    var companionEntry: CompanionHeaderEntry? {
        get { self[CompanionEntryKey.self] }
        set { self[CompanionEntryKey.self] = newValue }
    }
}

/// Adds the header avatar as the screen's leading trailing-bar item. Screens with a "⋯" menu
/// place `CompanionHeaderButton` themselves, just before it.
struct CompanionToolbar: ViewModifier {
    func body(content: Content) -> some View {
        content.toolbar { ToolbarItem(placement: .topBarTrailing) { CompanionHeaderButton() } }
    }
}

/// Home, Workspaces, Hosts and Settings beside a hidden sidebar: no bubble floats there on wide
/// windows, so the header carries the avatar (U1 iPad). Phones keep their floating bubble.
/// Kept for screens that used to carry the avatar beside a hidden sidebar. The chat list's header is
/// now the companion's one entry, so this adds nothing (Gemini counted three duplicate entries).
struct RootCompanionToolbar: ViewModifier {
    var enabled = true
    func body(content: Content) -> some View { content }
}

// MARK: - Companion crew avatar ring

enum CompanionRingVisual: Equatable {
    case none
    case working
    case needsYou
}

func companionAvatarRingVisual(_ ring: CompanionAvatarRing) -> CompanionRingVisual {
    switch ring {
    case .none: return .none
    case .working: return .working
    case .needs_you: return .needsYou
    }
}

func companionAvatarRingColor(_ ring: CompanionAvatarRing) -> Color? {
    switch ring {
    case .none: return nil
    case .working: return VerdeTheme.accent
    case .needs_you: return VerdeTheme.warning
    }
}

func companionAvatarRingAnimates(_ ring: CompanionAvatarRing, reduceMotion: Bool) -> Bool {
    ring == .working && !reduceMotion
}

/// Subtle crew-activity ring around a companion avatar (`needs_you`: orange, `working`: gentle
/// breathing pulse in accent when motion is allowed, steady accent ring when reduce-motion is on,
/// `none`: nothing drawn).
struct CompanionAvatarRingOverlay: View {
    let ring: CompanionAvatarRing
    var lineWidth: CGFloat = 2
    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion

    var body: some View {
        if let color = companionAvatarRingColor(ring) {
            let reduceMotion = systemReduceMotion || AppearanceSettings.shared.reducedMotion
            let animates = companionAvatarRingAnimates(ring, reduceMotion: reduceMotion)
            Circle()
                .strokeBorder(color, lineWidth: lineWidth)
                .modifier(Pulse(active: animates, minimum: 0.45, period: 1.8))
                .accessibilityHidden(true)
        }
    }
}

/// The companion's face in a top bar. A chat's bar and the companion's own bar both draw this one, in
/// the same 44-point slot after Back, so it stays put when a tap goes from one to the other.
struct CompanionBarFace: View {
    static let diameter: CGFloat = 40
    static let slot: CGFloat = 44

    let entry: CompanionRow
    var state: CompanionAvatarState = .idle
    var ring: CompanionAvatarRing = .none
    /// Talking, or a Live call: replaces the crew ring.
    var overrideRing: Color? = nil

    var body: some View {
        ZStack {
            Circle().fill(VerdeTheme.panel)
            if let overrideRing {
                Circle().strokeBorder(overrideRing, lineWidth: 2)
            } else if ring != .none {
                CompanionAvatarRingOverlay(ring: ring, lineWidth: 2)
            } else {
                Circle().strokeBorder(VerdeTheme.border, lineWidth: 1)
            }
            CompanionAvatar(entry: entry, state: state, width: Self.diameter * 0.62, badges: false, decorative: true)
        }
        .frame(width: Self.diameter, height: Self.diameter)
    }
}

/// Companion avatar wrapped with an optional crew-activity ring. Keeps the exact unringed layout
/// when `ring == .none`.
struct CompanionRingedAvatar: View {
    let entry: CompanionRow
    var state: CompanionAvatarState = .idle
    var size: CGFloat = 26
    var ring: CompanionAvatarRing = .none
    var badges = false
    var decorative = true

    var body: some View {
        if ring == .none {
            CompanionAvatar(entry: entry, state: state, width: size, badges: badges, decorative: decorative)
        } else {
            let diameter = size + 8
            ZStack {
                Circle().fill(VerdeTheme.panel)
                CompanionAvatarRingOverlay(ring: ring, lineWidth: 2)
                CompanionAvatar(entry: entry, state: state, width: size * 0.82, badges: badges, decorative: decorative)
            }
            .frame(width: diameter, height: diameter)
        }
    }
}

/// The list owns the shortcut while visible. Otherwise the chat header takes over.
struct CompanionHeaderButton: View {
    /// The chat on screen; the avatar stays off the companion's own conversation.
    var workspace: String? = nil
    var thread: String? = nil
    /// The chat list's own header, shown at every width.
    var inList = false
    @Environment(\.companionEntry) private var entry
    @Environment(\.adaptive) private var adaptive

    var body: some View {
        if let entry, inList || !adaptive.slotVisible {
            Group {
                if let favorite = entry.favorite, !entry.live.active {
                    // Only the active host's selected companion owns the Live and hold-to-talk hooks.
                    HStack(spacing: 0) {
                        if favorite.available, favorite.hostID == entry.model.browse.hostID,
                           favorite.row.id == entry.model.active?.id {
                            CompanionHeaderFace(entry: entry, active: favorite.row, hostID: favorite.hostID,
                                                available: favorite.available, favorite: favorite)
                        } else {
                            CompanionShortcutButton(entry: entry, target: favorite, inBar: !inList)
                        }
                        if inList {
                            SidebarCompanionChevron(entry: entry, currentHostID: favorite.hostID, currentRow: favorite.row,
                                                    currentHostLabel: favorite.hostLabel, currentAvailable: favorite.available)
                        }
                    }
                } else if entry.shortcuts.favorite != nil && !entry.live.active {
                    Button(action: entry.openRoster) {
                        Image(systemName: "star.slash").frame(width: 44, height: 44).contentShape(Rectangle())
                    }
                    .accessibilityLabel("Favorite unavailable. Show companions")
                } else if let active = displayFace(entry), !ownChat(entry.model) {
                    let selected = entry.sidebarDisplay?.selected
                    let currentHostID = selected?.hostID ?? entry.model.browse.hostID ?? ""
                    let currentHostLabel = selected?.hostLabel ?? entry.model.browse.hostLabel
                    let currentAvailable = selected?.available ?? (entry.model.browse.state.host?.phase == "ready" && entry.model.browse.state.networkAvailable)
                    HStack(spacing: 0) {
                        CompanionHeaderFace(entry: entry, active: active,
                                            hostID: currentHostID.isEmpty ? nil : currentHostID,
                                            available: currentAvailable)
                        if inList {
                            SidebarCompanionChevron(entry: entry, currentHostID: currentHostID, currentRow: active,
                                                    currentHostLabel: currentHostLabel, currentAvailable: currentAvailable)
                        }
                    }
                }
            }
            .task(id: entry.model.browse.hostID) {
                if inList { await entry.model.loadCrewIndex() }
            }
        }
    }

    /// Whether `body` shows anything, so a bar can leave the item out instead of keeping an empty slot.
    func isShown(_ entry: CompanionHeaderEntry?, adaptive: AdaptiveContext) -> Bool {
        guard let entry, inList || !adaptive.slotVisible else { return false }
        if entry.shortcuts.favorite != nil && !entry.live.active { return true }
        return displayFace(entry) != nil && !ownChat(entry.model)
    }

    private func displayFace(_ entry: CompanionHeaderEntry) -> CompanionRow? {
        if let display = entry.sidebarDisplay {
            if let selected = display.selected { return selected.row }
            return display.confirmedEmpty ? entry.model.face : nil
        }
        if let sole = entry.roster.entries.count == 1 ? entry.roster.entries.first : nil {
            return sole.row
        }
        if let lead = entry.roster.entries.first(where: { $0.row.lead }) ?? entry.roster.entries.first {
            return lead.row
        }
        return entry.model.face
    }

    private func ownChat(_ model: CompanionModel) -> Bool {
        guard let conversation = model.conversation, let workspace, let thread else { return false }
        return conversation.workspace == workspace && conversation.thread == thread
    }
}

private struct CompanionHeaderFace: View {
    let entry: CompanionHeaderEntry
    let active: CompanionRow
    var hostID: String? = nil
    var available = true
    var favorite: UnifiedCompanionEntry? = nil

    private func open() {
        if let favorite { entry.openShortcut(favorite.identity) } else { entry.open() }
    }
    @State private var press: PressIntent?
    @State private var pressStart = Date()
    @State private var holdTask: Task<Void, Never>?
    @State private var tapTask: Task<Void, Never>?
    @State private var cancelArmed = false

    var body: some View {
        let badge = favorite?.needsYou ?? (entry.roster.totalCount > 0 ? max(entry.roster.totalNeedsYou, entry.model.badgeCount) : entry.model.badgeCount)
        let failed = entry.model.failedCount
        let label = bubbleAccessibilityLabel(name: active.name, count: badge, failed: failed)
        let hint = entry.live.active ? "Ends the live conversation."
            : "Opens your companion. Touch and hold to talk, or use the Talk live action."
        face
            .overlay(alignment: .bottomTrailing) {
                if favorite != nil {
                    Image(systemName: "star.fill").font(.system(size: 11)).foregroundStyle(VerdeTheme.accent)
                        .padding(2).background(VerdeTheme.panel, in: Circle())
                }
            }
            .overlay(alignment: .topTrailing) { badgeView(badge, failed: failed) }
            .frame(width: CompanionBarFace.slot, height: CompanionBarFace.slot)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { value in changed(value) }
                .onEnded { value in ended(value) })
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(favorite.map { "Open \($0.row.name) on \($0.hostLabel)" } ?? label)
            .accessibilityValue(accessibilityValue)
            .accessibilityHint(hint)
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { activate() }
            .accessibilityAction(named: entry.live.active ? "End live conversation" : "Talk live") { entry.live.toggle() }
            .accessibilityAction(named: "Settings") { entry.settings() }
            .accessibilityIdentifier(favorite == nil ? "companion-header" : "companion-favorite")
            .focusable()
            .onKeyPress(keys: [.return, .space]) { _ in activate(); return .handled }
    }

    private func activate() {
        if entry.live.active { entry.live.end() } else { open() }
    }

    private var accessibilityValue: String {
        if entry.live.active { return "Live conversation" }
        if entry.voice.listening { return "Listening" }
        return entry.voice.speaking ? "Speaking" : entry.model.accessibilityStatus
    }

    private var crewRing: CompanionAvatarRing {
        guard available else { return .none }
        return entry.model.crewSummary(for: active.id, hostID: hostID).avatar_ring
    }

    private var face: some View {
        let overrideRing: Color? = press == .talk
            ? (cancelArmed ? VerdeTheme.danger : VerdeTheme.accent)
            : (entry.live.active ? VerdeTheme.accent : nil)
        return CompanionBarFace(entry: active, state: entry.model.presence.state, ring: crewRing, overrideRing: overrideRing)
    }

    @ViewBuilder private func badgeView(_ badge: Int, failed: Int) -> some View {
        if badge == 0 && failed > 0 {
            Circle().fill(VerdeTheme.danger).frame(width: 10, height: 10)
                .overlay(Circle().stroke(VerdeTheme.panel, lineWidth: 1.5))
                .offset(x: 1, y: 1)
                .accessibilityHidden(true)
        } else if badge > 0 {
            Text(badge > 99 ? "99+" : "\(badge)")
                .font(VerdeTheme.ui(10, bold: true)).foregroundStyle(Color.white)
                .padding(.horizontal, 4).frame(minWidth: 17, minHeight: 17)
                .background(VerdeTheme.danger, in: Capsule())
                .overlay(Capsule().stroke(VerdeTheme.panel, lineWidth: 1.5))
                .offset(x: 2, y: -1)
                .accessibilityHidden(true)
        }
    }

    private func distance(_ value: DragGesture.Value) -> CGFloat {
        (value.translation.width * value.translation.width + value.translation.height * value.translation.height).squareRoot()
    }

    private func changed(_ value: DragGesture.Value) {
        if press == nil {
            press = .undecided
            pressStart = Date()
            cancelArmed = false
            holdTask?.cancel()
            if !entry.live.active {
                holdTask = Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(Int(PressRules.holdDelay * 1000)))
                    guard !Task.isCancelled, press == .undecided else { return }
                    startTalking()
                }
            }
        }
        if press == .talk { cancelArmed = talkCancelled(distance: distance(value)) }
        else if press == .undecided && distance(value) > PressRules.slop { press = .reposition; holdTask?.cancel() }
    }

    private func startTalking() {
        holdTask?.cancel()
        press = .talk
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        Task { @MainActor in
            if !(await entry.voice.start()) { UINotificationFeedbackGenerator().notificationOccurred(.error) }
        }
    }

    private func ended(_ value: DragGesture.Value) {
        holdTask?.cancel()
        let intent = press ?? .undecided
        let cancelled = cancelArmed || talkCancelled(distance: distance(value))
        press = nil
        cancelArmed = false
        switch intent {
        case .talk:
            if cancelled { entry.voice.cancel(); return }
            Task { @MainActor in
                if let text = await entry.voice.finish() {
                    entry.voice.pendingPrompt = text
                    open()
                }
            }
        case .undecided: tapped()
        case .reposition: break
        }
    }

    /// Tap opens the sheet, double tap starts Live; while Live, a tap ends it.
    private func tapped() {
        if entry.live.active {
            tapTask?.cancel(); tapTask = nil
            entry.live.end()
            return
        }
        if let pending = tapTask {
            pending.cancel()
            tapTask = nil
            Task { await entry.live.start() }
            return
        }
        tapTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(Int(PressRules.doubleTapWindow * 1000)))
            guard !Task.isCancelled else { return }
            tapTask = nil
            open()
        }
    }
}

/// Small dropdown chevron beside the sidebar header avatar; opens the unified companion switcher
/// listing every companion across paired hosts, companion settings, and "Add new companion".
private struct SidebarCompanionChevron: View {
    let entry: CompanionHeaderEntry
    let currentHostID: String
    let currentRow: CompanionRow
    let currentHostLabel: String?
    let currentAvailable: Bool
    @State private var switcherOpen = false

    var body: some View {
        let items = buildCompanionSwitcherItems(
            roster: entry.roster,
            currentHostID: currentHostID,
            currentEntry: currentRow,
            currentHostLabel: currentHostLabel,
            fallbackCompanions: entry.model.companions,
            currentAvailable: currentAvailable
        )
        Button {
            switcherOpen = true
        } label: {
            Image(systemName: "chevron.down")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(VerdeTheme.muted)
                .frame(width: 24, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Switch companion")
        .accessibilityHint("Shows all companions to switch or add a new one.")
        .accessibilityIdentifier("sidebar-companion-switcher")
        .popover(isPresented: $switcherOpen, attachmentAnchor: .rect(.bounds), arrowEdge: .top) {
            CompanionSwitcherPopover(
                items: items,
                canAdd: entry.canAddCompanion && entry.newCompanion != nil,
                onSelect: { item in
                    switcherOpen = false
                    if let openCompanion = entry.openCompanion {
                        openCompanion(item.hostID, item.companionID)
                    } else {
                        entry.open()
                    }
                },
                onAddNew: {
                    switcherOpen = false
                    entry.newCompanion?()
                },
                onSettings: {
                    switcherOpen = false
                    entry.settings()
                }
            )
            .presentationCompactAdaptation(.popover)
        }
    }
}
