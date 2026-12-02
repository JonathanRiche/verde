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
    /// The "Companions" row in the workspace list and sidebar.
    var listRow: Bool
    /// Home's "Create your first companion" card.
    var homeCard: Bool
}

/// Which entry points show. `companionCount` is nil until the list has loaded, so the Home card
/// never flashes before the host has answered.
func companionEntryVisibility(showShortcuts: Bool, available: Bool, companionCount: Int?) -> CompanionEntryVisibility {
    let shown = showShortcuts && available
    return CompanionEntryVisibility(listRow: shown, homeCard: shown && companionCount == 0)
}

/// The workspace list beside the Companions row: the row stands for `verde-companions`, so that
/// workspace is listed once. With the row hidden the workspace shows like any other.
func workspacesBesideCompanionRow(_ items: [Workspace], rowShown: Bool) -> [Workspace] {
    rowShown ? items.filter { $0.workspace_id != companionsWorkspaceID } : items
}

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
