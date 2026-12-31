import SwiftUI

private struct PairingTarget: Identifiable { let id: String }

private struct Confirmation: Identifiable {
    enum Kind { case signOut, removeAnyway, forget }
    let id: String
    let name: String
    let kind: Kind
}

/// The Devices page as its own sheet ("Manage devices…" from the chat list's device menu).
/// `onDone` adds a Done button; `onUse` runs after making a paired host the main device.
struct HostsScreen: View {
    let model: HostsModel
    var onUse: () -> Void = {}
    var onDone: (() -> Void)? = nil

    var body: some View {
        NavigationStack {
            HostsScreenList(model: model, onUse: onUse)
                .toolbar {
                    if let onDone { ToolbarItem(placement: .confirmationAction) { BarButton("Done", bold: true, action: onDone).keyboardShortcut(.cancelAction) } }
                }
        }
    }
}

/// Settings › Devices: the host catalog, the main host (the companion's and theme's), pairing
/// entry and sign-out. People see hosts as devices; "host" stays in code and protocol.
struct HostsScreenList: View {
    let model: HostsModel
    var onUse: () -> Void = {}
    @State private var adding = false
    @State private var confirmation: Confirmation?

    var body: some View {
        List {
            if let error = model.error {
                Text(error).foregroundStyle(.red).accessibilityIdentifier("hostsError")
            }
            if model.loading {
                if model.busy { ProgressView() }
                else { Button("Retry loading devices") { model.load() } }
            } else {
                if model.rows.isEmpty { Text("No saved devices. Add a device to pair with verde.") }
                ForEach(model.rows, id: \.saved.id) { row in
                    Section { HostCard(model: model, row: row, onUse: onUse) { confirmation = $0 } }
                }
                Section {
                    Button { adding = true } label: { Label("Pair a device", systemImage: "plus") }
                        .buttonStyle(TonalButtonStyle())
                        .listRowSeparator(.hidden)
                        .disabled(model.rows.count >= HostsModel.maxHosts)
                        .accessibilityIdentifier("addHost")
                }
            }
        }
        // S32 / I14-6: sentence-case headers in sheets too (the root setting stops at a sheet).
        .headerProminence(.increased)
        .modifier(ReadableListWidth())
        .navigationTitle("Devices").navigationBarTitleDisplayMode(.inline)
        .listStyle(.plain).scrollContentBackground(.hidden).background(VerdeTheme.background)
        .modifier(AddHostAlert(model: model, isPresented: $adding))
        // Pairing opens over this page (Settings › Devices or the Devices sheet), which the root
        // can't present over while this sheet is up.
        .accessibleSheet(item: Binding(get: { model.pairing.map(PairingTarget.init) }, set: { model.showPairing($0?.id) })) { target in
            if let session = model.session(target.id) {
                PairingView(model: session) { model.showPairing(nil) }
            }
        }
        .alert(confirmation.map(confirmationTitle) ?? "",
               isPresented: Binding(get: { confirmation != nil }, set: { if !$0 { confirmation = nil } }),
               presenting: confirmation) { item in
            switch item.kind {
            case .forget:
                Button("Forget", role: .destructive) { model.forget(item.id) }
                    .accessibilityIdentifier("forgetHostConfirm")
            case .removeAnyway:
                Button("Remove anyway", role: .destructive) { model.signOut(item.id, forget: true) }
            case .signOut:
                Button("Sign out", role: .destructive) { model.signOut(item.id) }
            }
            Button("Cancel", role: .cancel) {}
        } message: { item in
            switch item.kind {
            case .forget: Text(forgetHostMessage(localDeviceModel))
            case .removeAnyway:
                Text("This removes the local credential and host trust. This device may remain listed on the desktop until you revoke it there.")
            case .signOut:
                Text("verde will revoke this \(localDeviceModel)'s access to this host and remove its local credential and trust. Other hosts stay paired.")
            }
        }
    }
}

private func confirmationTitle(_ item: Confirmation) -> String {
    switch item.kind {
    case .forget: return forgetHostTitle(item.name)
    case .removeAnyway: return "Remove \(item.name) from this \(localDeviceModel)?"
    case .signOut: return "Sign out of \(item.name)?"
    }
}

/// Names a new host slot, then `HostsModel.add` opens its pairing sheet.
struct AddHostAlert: ViewModifier {
    let model: HostsModel
    @Binding var isPresented: Bool
    @State private var label = ""

    func body(content: Content) -> some View {
        content
        .alert("Pair a device", isPresented: $isPresented) {
            TextField("Device name", text: $label)
            Button("Continue") {
                model.add(label: label)
                label = ""
            }
            Button("Cancel", role: .cancel) { label = "" }
        }
        .onChange(of: label) { _, value in if value.count > 128 { label = String(value.prefix(128)) } }
    }
}

private struct HostCard: View {
    let model: HostsModel
    let row: HostRow
    let onUse: () -> Void
    let confirm: (Confirmation) -> Void
    @State private var renaming = false
    @State private var nickname = ""

    /// Paired with nothing to review: a tap uses it.
    private var usable: Bool { row.view?.auth_state == "paired" && row.view?.trust_proposal == nil }

    private func open(_ id: String) {
        guard usable else { model.showPairing(id); return }
        if model.active == id || model.select(id) { onUse() }
    }

    var body: some View {
        let id = row.saved.id
        let pending = row.busy || row.operation?.state == "pending"
        let failure = row.operation?.error ?? row.view?.error
        let status = hostStatus(row)
        let ownership = HostOwnership.normalize(row.saved.ownership)
        let isGuest = ownership == HostOwnership.guest
        let isUnconfirmed = ownership == HostOwnership.unconfirmed
        let links = model.peerLinks[id] ?? []
        // S22: a list row: tap to use the host (or review its pairing); actions in the row menu.
        HStack(spacing: 4) {
            Button { open(id) } label: {
                HStack(spacing: 10) {
                    Circle().fill(hostDotColor(row)).frame(width: 12, height: 12).accessibilityHidden(true)
                    // The status is part of the row's text, never the dot's colour alone.
                    VStack(alignment: .leading, spacing: 2) {
                        Text(row.saved.label).font(VerdeTheme.ui(16, bold: true))
                        Text(model.active == id ? "\(status) · Main device" : status).font(VerdeTheme.ui(13)).foregroundStyle(VerdeTheme.muted)
                            .accessibilityIdentifier("hostStatus")
                    }
                    Spacer(minLength: 4)
                    Image(systemName: model.active == id ? "checkmark" : "chevron.right")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(model.active == id ? VerdeTheme.accent : VerdeTheme.subtle)
                        .accessibilityHidden(true)
                }
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(pending || row.fatal)
            .accessibilityElement(children: .combine)
            .accessibilityHint(usable ? (model.active == id ? "Your main device" : "Makes this your main device, for the companion and theme") : "Reviews the pairing")
            .accessibilityIdentifier("host-row-\(id)")
            Menu {
                Button("Rename machine") { nickname = row.saved.label; renaming = true }
                if ownership != HostOwnership.owned {
                    Button("Mark as my computer") {
                        model.setOwnership(id, ownership: HostOwnership.owned)
                    }
                }
                if ownership != HostOwnership.guest {
                    Button("Mark as shared / guest device") {
                        model.setOwnership(id, ownership: HostOwnership.guest)
                    }
                }
                if !usable && row.view?.auth_state != "signing_out" { Button("Pair / review host") { model.showPairing(id) } }
                if row.fatal || failure?.retryable == true { Button("Retry connection") { model.retry(id) } }
                if let view = row.view, !["loading", "signed_out", "signing_out"].contains(view.auth_state) {
                    Button("Sign out", role: .destructive) { confirm(Confirmation(id: id, name: row.saved.label, kind: .signOut)) }
                }
                // A direct way to drop a dead or unwanted pairing, without a sign-out the host can't confirm.
                if canForgetHost(row) {
                    Button(forgetHostAction, role: .destructive) { confirm(Confirmation(id: id, name: row.saved.label, kind: .forget)) }
                        .accessibilityIdentifier("forgetThisHost")
                }
            } label: { Image(systemName: "ellipsis").frame(width: 44, height: 44).contentShape(Rectangle()).accessibilityLabel("Machine actions") }
            .buttonStyle(.borderless)
            .disabled(pending)
            .alert("Rename machine", isPresented: $renaming) {
                TextField("Name on this \(localDeviceModel)", text: $nickname)
                Button("Cancel", role: .cancel) {}
                Button("Save") { model.rename(id, label: nickname) }
                    .disabled(nickname.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || nickname.count > 128)
            } message: { Text("This nickname is saved on this \(localDeviceModel).") }
        }
        if usable && isUnconfirmed {
            VStack(alignment: .leading, spacing: 6) {
                Text("Confirm whether this is your computer before auto-linking")
                    .font(VerdeTheme.ui(13))
                    .foregroundStyle(VerdeTheme.muted)
                HStack(spacing: 12) {
                    Button("My computer") {
                        model.setOwnership(id, ownership: HostOwnership.owned)
                    }
                    .font(VerdeTheme.ui(13, bold: true))
                    .buttonStyle(.borderless)
                    .disabled(pending)
                    Button("Shared / guest") {
                        model.setOwnership(id, ownership: HostOwnership.guest)
                    }
                    .font(VerdeTheme.ui(13))
                    .buttonStyle(.borderless)
                    .disabled(pending)
                }
            }
        } else if usable && isGuest {
            Text("Shared device · Not auto-linked")
                .font(VerdeTheme.ui(13))
                .foregroundStyle(VerdeTheme.muted)
        } else if usable && !links.isEmpty {
            ForEach(links) { link in
                HStack(spacing: 8) {
                    Text(link.detail)
                        .font(VerdeTheme.ui(13))
                        .foregroundStyle(link.state == PeerIntroCoordinator.stateRevoked ? .red : VerdeTheme.muted)
                    Spacer(minLength: 4)
                    if link.canReconnect {
                        Button("Reconnect") {
                            model.reconnectPeer(sourceHostID: id, targetKey: link.targetRuntimeID ?? link.targetHostID)
                        }
                        .font(VerdeTheme.ui(13, bold: true))
                        .buttonStyle(.borderless)
                    }
                }
            }
        }
        if usable { BrowserSignInLink(hostID: id, computer: row.saved.label) }
        if failure?.code == "sign_out_unconfirmed" {
            Text("Sign out could not be confirmed. Your local pairing is still saved.")
            Text("If you remove it anyway, this device may remain listed on the desktop. Revoke it there when you can.")
                 .font(VerdeTheme.ui(13)).foregroundStyle(.secondary)
            Button("Retry sign out") { model.signOut(id) }.disabled(pending)
            Button("Remove from this \(localDeviceModel) anyway") { confirm(Confirmation(id: id, name: row.saved.label, kind: .removeAnyway)) }
                .disabled(pending).accessibilityIdentifier("forgetHost")
        } else if failure?.code == "sign_out_delete_failed" {
            Text("Local data could not be removed. Unlock your phone and retry.")
            Button("Retry removal") { model.retry(id) }.disabled(pending)
        } else if row.view?.auth_state == "signed_out" {
            Text("Local credential and host trust have been removed.")
            Button("Remove from hosts") { model.remove(id) }
            Button("Pair again") { model.showPairing(id) }
        } else if row.fatal || failure?.retryable == true {
            Button("Retry connection") { model.retry(id) }.disabled(pending).frame(minHeight: 44)
        }
        if pending {
            VStack(alignment: .leading) {
                ProgressView().progressViewStyle(.linear)
                Text("Finishing host action…") .font(VerdeTheme.ui(13))
            }
        }

    }
}
