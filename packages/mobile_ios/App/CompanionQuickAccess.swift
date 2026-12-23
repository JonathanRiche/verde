import SwiftUI

/// Keep the favorite independent of the server's lead and the most recently opened chat.
struct CompanionQuickAccess: View {
    let roster: UnifiedCompanionRoster
    @AppStorage(CompanionShortcuts.key) private var stored = Data()
    @State private var editing = false

    var body: some View {
        Button { editing = true } label: {
            Label("Quick access", systemImage: "star")
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        }
        .accessibilityIdentifier("companions-quick-access")
        .accessibleSheet(isPresented: $editing) {
            CompanionShortcutEditor(roster: roster, draft: .read(stored)) { stored = $0.data }
        }
    }
}

private struct CompanionShortcutEditor: View {
    let roster: UnifiedCompanionRoster
    @State var draft: CompanionShortcuts
    let save: (CompanionShortcuts) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(roster.entries) { entry in editorRow(entry) }
                    ForEach(draft.ordered.filter { key in !roster.entries.contains { $0.identity == key } }, id: \.self) { key in
                        Button(key == draft.favorite ? "Remove unavailable favorite" : "Remove unavailable pin") {
                            if key == draft.favorite { draft.toggleFavorite(key) } else { draft.togglePin(key) }
                        }
                    }
                } header: {
                    Text("Star one favorite for the header. Pin up to two more for the sidebar.").textCase(nil)
                }
                Toggle("Show pins on phone", isOn: $draft.showOnPhone)
            }
            .navigationTitle("Quick access")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { save(draft); dismiss() }.keyboardShortcut(.defaultAction)
                }
            }
        }
        .tint(VerdeTheme.accent)
    }

    private func editorRow(_ entry: UnifiedCompanionEntry) -> some View {
        let id = entry.identity
        let favorite = draft.favorite == id
        let pinned = draft.pins.contains(id)
        let name = entry.row.name + " on " + entry.hostLabel
        return HStack(spacing: 4) {
            Button { draft.toggleFavorite(id) } label: {
                HStack {
                    CompanionAvatar(entry: entry.row, width: 32, badges: false, decorative: true)
                    VStack(alignment: .leading) {
                        Text(entry.row.name).foregroundStyle(VerdeTheme.text)
                        Text(entry.hostLabel).font(.caption).foregroundStyle(VerdeTheme.muted)
                    }
                    Spacer(minLength: 0)
                    Image(systemName: favorite ? "star.fill" : "star")
                        .foregroundStyle(favorite ? VerdeTheme.accent : VerdeTheme.muted)
                }
                .frame(minHeight: 44).contentShape(Rectangle())
            }
            .accessibilityLabel((favorite ? "Remove favorite " : "Make favorite ") + name)
            .hoverEffect()
            Button { draft.togglePin(id) } label: {
                Image(systemName: pinned ? "pin.fill" : "pin").frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .accessibilityLabel((pinned ? "Unpin " : "Pin ") + name)
            .disabled(favorite || (!pinned && draft.pins.count >= 2))
            .hoverEffect()
        }
        .buttonStyle(.borderless)
    }
}

extension CompanionHeaderEntry {
    var pinnedEntries: [UnifiedCompanionEntry] {
        shortcuts.ordered.compactMap { roster.find(hostID: $0.hostID, companionID: $0.companionID) }
    }

    var favorite: UnifiedCompanionEntry? {
        guard let id = shortcuts.favorite else { return nil }
        return roster.find(hostID: id.hostID, companionID: id.companionID)
    }

    func showsDock(in layout: AdaptiveContext) -> Bool {
        (layout.slotVisible || shortcuts.showOnPhone) && !pinnedEntries.isEmpty
    }
}

/// Shared hit target for the list dock and the compact header. A tap never starts Live.
struct CompanionShortcutButton: View {
    let entry: CompanionHeaderEntry
    let target: UnifiedCompanionEntry
    var caption = false
    /// In a chat's top bar, where it is drawn like the companion's own bar.
    var inBar = false

    var body: some View {
        let favorite = target.identity == entry.shortcuts.favorite
        let duplicate = entry.pinnedEntries.filter { $0.row.name == target.row.name }.count > 1
        let crewRing: CompanionAvatarRing = target.available
            ? entry.model.crewSummary(for: target.row.id, hostID: target.hostID).avatar_ring
            : .none
        Button { entry.openShortcut(target.identity) } label: {
            VStack(spacing: 2) {
                ZStack {
                    if inBar {
                        CompanionBarFace(entry: target.row, state: target.available ? .idle : .blocked, ring: crewRing)
                    } else {
                        if crewRing != .none {
                            Circle().fill(VerdeTheme.panel)
                            CompanionAvatarRingOverlay(ring: crewRing, lineWidth: 2)
                        }
                        CompanionAvatar(entry: target.row, state: target.available ? .idle : .blocked,
                                        width: crewRing != .none ? 26 : 32, badges: false, decorative: true)
                    }
                }
                .frame(width: inBar ? CompanionBarFace.diameter : 38, height: inBar ? CompanionBarFace.diameter : 38)
                    .overlay(alignment: .bottomTrailing) {
                        if favorite {
                            Image(systemName: "star.fill").font(.system(size: 11)).foregroundStyle(VerdeTheme.accent)
                                .padding(2).background(VerdeTheme.panel, in: Circle())
                        }
                    }
                    .overlay(alignment: .topTrailing) {
                        if target.needsYou > 0 {
                            Circle().fill(VerdeTheme.warning).frame(width: 8, height: 8)
                        }
                    }
                if caption {
                    Text(target.row.name).font(VerdeTheme.ui(12)).lineLimit(1)
                    if duplicate { Text(target.hostLabel).font(VerdeTheme.ui(11)).lineLimit(1) }
                }
            }
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(favorite ? VerdeTheme.accent : VerdeTheme.text)
        .opacity(target.available ? 1 : 0.55)
        .hoverEffect()
        .accessibilityLabel("Open \(target.row.name) on \(target.hostLabel)")
        .accessibilityValue(target.available ? (target.needsYou > 0 ? "\(target.needsYou) needs you" : "") : "Offline")
        .accessibilityIdentifier(favorite ? "companion-favorite" : "companion-pin")
    }
}

struct CompanionDock: View {
    let entry: CompanionHeaderEntry

    var body: some View {
        HStack(alignment: .top, spacing: 4) {
            ForEach(entry.pinnedEntries) { target in
                CompanionShortcutButton(entry: entry, target: target, caption: true)
                    .frame(maxWidth: .infinity)
            }
            Button(action: entry.openRoster) {
                VStack(spacing: 2) {
                    Image(systemName: "square.grid.2x2").frame(height: 38)
                    Text("All").font(VerdeTheme.ui(12))
                }
                .frame(minWidth: 44, maxWidth: .infinity, minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .hoverEffect()
            .accessibilityLabel("All companions")
        }
        .accessibilityIdentifier("companion-dock")
    }
}
