import SwiftUI

/*
 * Always-available ways in to the companions: a "Companions" row at the top of the workspace list
 * and sidebar (standing in for the daemon's `verde-companions` workspace), a "Create your first
 * companion" card on Home, and "New companion" actions. The `show_companion_entry_points`
 * preference (on by default) hides the row and the card; the bubble and the sheet's own
 * "New companion" stay.
 */

/// The daemon-owned workspace that holds every companion's thread.
let companionsWorkspaceID = "verde-companions"

/// What the entry points need from the root view. Nil when this host has no companions support.
struct CompanionLauncher {
    let model: CompanionModel
    /// Opens the companion sheet (or pane); it shows Create when there are no companions yet.
    let open: () -> Void
    /// Opens the New companion sheet.
    let create: () -> Void
}

private struct CompanionLauncherKey: EnvironmentKey { static let defaultValue: CompanionLauncher? = nil }

extension EnvironmentValues {
    var companionLauncher: CompanionLauncher? {
        get { self[CompanionLauncherKey.self] }
        set { self[CompanionLauncherKey.self] = newValue }
    }
}

/// "Show Companions shortcuts" as stored (on when never set).
func companionShortcutsEnabled(_ defaults: UserDefaults = .standard) -> Bool {
    defaults.object(forKey: CompanionLookPrefs.showEntryPointsKey) as? Bool ?? CompanionLookPrefs.showEntryPointsDefault
}

struct CompanionEntryVisibility: Equatable {
    /// The "Companions" row in the workspace list and sidebar (R2: stays when shortcuts are off).
    var listRow: Bool
    /// Home's "Create your first companion" card.
    var homeCard: Bool
    /// R2.3: the Companions tab, first in the bottom bar.
    var tab: Bool
}

/// Which entry points show. `companionCount` is nil until the list has loaded, so the Home card
/// never flashes before the host has answered. R2.3: "Show Companions shortcuts" hides the tab and
/// the Home card; the drawer row and the bubble remain.
func companionEntryVisibility(showShortcuts: Bool, available: Bool, companionCount: Int?) -> CompanionEntryVisibility {
    let shown = showShortcuts && available
    return CompanionEntryVisibility(listRow: available, homeCard: shown && companionCount == 0, tab: shown)
}

/// R3: workspaces as people see them. `verde-companions` is never listed as a workspace on iOS;
/// the Companions row, tab and sheet are its view.
func listedWorkspaces(_ items: [Workspace]) -> [Workspace] {
    items.filter { $0.workspace_id != companionsWorkspaceID }
}

/// The workspace list beside the Companions row (R3: never lists `verde-companions`, row or not).
func workspacesBesideCompanionRow(_ items: [Workspace], rowShown: Bool) -> [Workspace] { listedWorkspaces(items) }

/// The row's second line: who is there, or the way to start.
func companionRowSubtitle(names: [String]?) -> String {
    guard let names else { return "Your companions" }
    switch names.count {
    case 0: return "Create your first companion"
    case 1: return names[0]
    case 2: return "\(names[0]) and \(names[1])"
    default: return "\(names[0]), \(names[1]) +\(names.count - 2)"
    }
}

/// The spoken label for the row.
func companionRowAccessibilityLabel(names: [String]?, needsYou: Int) -> String {
    var parts = ["Companions", companionRowSubtitle(names: names)]
    if needsYou > 0 { parts.append(needsYouCount(needsYou)) }
    return parts.joined(separator: ", ")
}

/// "Companions, 2 need you".
func companionTabAccessibilityLabel(needsYou: Int) -> String {
    needsYou > 0 ? "Companions, " + needsYouCount(needsYou) : "Companions"
}

/// The bottom bar's Companions tab: the active companion's face with the needs-you badge.
struct CompanionTabIcon: View {
    let model: CompanionModel
    var size: CGFloat = 20

    var body: some View {
        CompanionAvatar(entry: model.face ?? .placeholder, state: model.presence.state, width: size, badges: false, decorative: true)
            .frame(width: size + 4, height: size + 4)
            .overlay(alignment: .topTrailing) {
                let count = model.badgeCount
                if count > 0 {
                    Text(count > 99 ? "99+" : "\(count)").font(.system(size: 9, weight: .bold)).foregroundStyle(.white)
                        .padding(.horizontal, 4).frame(minWidth: 14, minHeight: 14)
                        .background(VerdeTheme.warning, in: Capsule())
                        .offset(x: 8, y: -6)
                }
            }
    }
}

/// The "Companions" row: avatar, names, the needs-you count and a "+" for a new companion.
struct CompanionsEntryRow: View {
    let launcher: CompanionLauncher

    var body: some View {
        let model = launcher.model
        let names: [String]? = model.list.map { list in list.companions.map(\.name) }
        let count = model.badgeCount
        HStack(spacing: 4) {
            Button(action: launcher.open) {
                HStack(spacing: 10) {
                    CompanionAvatar(entry: model.face ?? .placeholder, state: model.presence.state, width: 22, badges: false, decorative: true)
                        .frame(width: 26, height: 26)
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Companions").font(VerdeTheme.ui(14, bold: true)).foregroundStyle(VerdeTheme.text)
                        Text(companionRowSubtitle(names: names)).font(VerdeTheme.ui(12)).foregroundStyle(VerdeTheme.muted).lineLimit(1)
                    }
                    Spacer(minLength: 0)
                    if count > 0 { AttentionBadge(text: "\(count)") }
                }
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(companionRowAccessibilityLabel(names: names, needsYou: count))
            .accessibilityHint(names?.isEmpty == true ? "Opens New companion." : "Opens your companion.")
            .accessibilityIdentifier("companions-entry")
            if model.list?.isFull != true {
                Button(action: launcher.create) {
                    Image(systemName: "plus").font(.system(size: 15, weight: .semibold))
                        .frame(width: 44, height: 44).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(VerdeTheme.accent)
                .accessibilityLabel("New companion")
                .accessibilityIdentifier("companions-entry-new")
            }
        }
    }
}

/// Home's empty state while no companion exists.
struct CreateFirstCompanionCard: View {
    let launcher: CompanionLauncher

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            CompanionAvatar(appearance: CompanionAppearance(), width: 44, badges: false, decorative: true)
                .frame(width: 48, height: 48)
            VStack(alignment: .leading, spacing: 8) {
                Text("Create your first companion").font(VerdeTheme.ui(15, bold: true)).accessibilityAddTraits(.isHeader)
                Text("A companion lives in its own Companions workspace and can run and check work across all of your workspaces.")
                    .font(VerdeTheme.ui(13)).foregroundStyle(VerdeTheme.muted)
                Button(action: launcher.create) { Label("New companion", systemImage: "plus") }
                    .buttonStyle(PrimaryButtonStyle(fullWidth: false))
                    .accessibilityIdentifier("home-new-companion")
            }
        }
        .padding(.vertical, 8)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("home-create-companion")
    }
}

/// "Asked Juniper", "Asked Juniper · queued".
func companionAskedText(name: String, status: String) -> String {
    switch status {
    case "queued": return "Asked \(name) · queued"
    case "deferred": return "Asked \(name) · will reply later"
    default: return "Asked \(name)"
    }
}

/// R2.3 in a normal chat: "started by <Name>" with "↩ Back to <Name>" for a chat a companion opened,
/// and "Asked <Name>" after an @mention from this chat.
struct CompanionStartedByBar: View {
    let workspaceID: String
    let threadID: String
    let browse: BrowseModel
    @Environment(\.companionLauncher) private var launcher
    @Environment(\.returnToCompanion) private var returnToCompanion

    /// The other hosts that can say whether one of their companions started this chat.
    private var readyHosts: String {
        browse.hosts.rows.filter { $0.view?.phase == "ready" }.map(\.saved.id).joined(separator: ",")
    }

    var body: some View {
        VStack(spacing: 0) {
            if let launcher, let row = launcher.model.startedBy(workspace: workspaceID, thread: threadID) {
                startedBy(row) { open(row, launcher: launcher) }
            } else if let returnToCompanion, let owner = remoteCrewChatOwner(browse, workspace: workspaceID, thread: threadID) {
                startedBy(owner.row) { returnToCompanion(owner.hostID, owner.row.id) }
            }
            if let launcher, let asked = launcher.model.lastAsked(workspace: workspaceID, thread: threadID) {
                HStack(spacing: 6) {
                    CompanionAvatar(entry: asked.row, width: 18, badges: false, decorative: true).frame(width: 22, height: 22)
                    Text(companionAskedText(name: asked.row.name, status: asked.status)).font(VerdeTheme.ui(12)).foregroundStyle(VerdeTheme.muted)
                    Spacer(minLength: 4)
                    back(asked.row, label: "Open \(asked.row.name)") { open(asked.row, launcher: launcher) }
                }
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("chat-asked-companion")
            }
        }
        .padding(.horizontal, 12)
        .task(id: readyHosts) {
            if let launcher { await launcher.model.loadCrewIndex() }
            CompanionModel.loadOtherCrewIndexes(browse)
        }
    }

    private func startedBy(_ row: CompanionRow, back action: @escaping () -> Void) -> some View {
        HStack(spacing: 8) {
            HStack(spacing: 6) {
                CompanionAvatar(entry: row, width: 18, badges: false, decorative: true).frame(width: 22, height: 22)
                Text("started by \(row.name)").font(VerdeTheme.ui(12)).foregroundStyle(VerdeTheme.muted).lineLimit(1)
            }
            .accessibilityElement(children: .combine)
            Spacer(minLength: 4)
            back(row, label: "↩ Back to \(row.name)", action: action)
        }
        .accessibilityIdentifier("chat-started-by")
    }

    private func open(_ row: CompanionRow, launcher: CompanionLauncher) {
        Task {
            await launcher.model.select(row.id)
            launcher.open()
        }
    }

    private func back(_ row: CompanionRow, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(label).font(VerdeTheme.ui(12, bold: true)).lineLimit(1)
                .padding(.horizontal, 10).padding(.vertical, 5)
                .background(VerdeTheme.accent.opacity(0.14), in: Capsule())
                .frame(minHeight: 44).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label.replacingOccurrences(of: "↩ ", with: ""))
        .accessibilityHint("Opens \(row.name).")
        .accessibilityIdentifier("chat-back-to-companion")
    }
}

/// R5: "Setting up · <Name> is getting to know you" while onboarding is pending.
struct CompanionSetupNote: View {
    let name: String

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "sparkles").font(.system(size: 11)).foregroundStyle(VerdeTheme.accent).accessibilityHidden(true)
            Text(companionSetupNote(name: name)).font(VerdeTheme.ui(12)).foregroundStyle(VerdeTheme.muted).lineLimit(2)
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("companion-setup-note")
    }
}
