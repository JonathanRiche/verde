import SwiftUI
import UIKit

/// What an approved browser may do. The wire values and names are the desktop's.
enum SignInPreset: String, CaseIterable, Identifiable {
    case full, chat, monitor

    var id: String { rawValue }
    var label: String {
        switch self {
        case .full: return "Full"
        case .chat: return "Chat"
        case .monitor: return "Monitor"
        }
    }
    var detail: String {
        switch self {
        case .full: return "Chats, terminals, files and running tasks."
        case .chat: return "Chat, with your approval for changes. Look at terminals and files."
        case .monitor: return "Look only. It can't change anything."
        }
    }
    static func label(_ wire: String?) -> String { wire.flatMap(SignInPreset.init(rawValue:))?.label ?? "Custom" }
}

/// "Sam (sam@example.com)", or the login alone.
func signInPerson(_ request: SignInRequest) -> String {
    let name = request.requester_name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    return name.isEmpty || name == request.requester_login ? request.requester_login : "\(name) (\(request.requester_login))"
}

/// "2:05" left.
func signInTimeLeft(_ expiresAtMs: Int64, _ nowMs: Int64) -> String {
    let seconds = Int((max(0, expiresAtMs - nowMs) + 999) / 1000)
    return String(format: "%d:%02d", seconds / 60, seconds % 60)
}

/// Read out letter by letter: "7, K, Q, 4".
func spokenCode(_ code: String) -> String { code.map(String.init).joined(separator: ", ") }

/// How long Allow and Deny wait after a request appears.
let signInArmDelay: Duration = .milliseconds(600)

/// What the sheet shows at this moment: a request whose time ran out is gone, whatever was read last.
func signInShownPhase(_ prompt: SignInPrompt, nowMs: Int64) -> SignInPhase {
    guard prompt.phase == .ask, !prompt.sending else { return prompt.phase }
    guard let request = prompt.request, nowMs < request.expires_at_ms else { return .gone }
    return .ask
}

func signInMessage(_ phase: SignInPhase, _ prompt: SignInPrompt, device: String = localDeviceModel) -> String {
    switch phase {
    case .allowed: return "Allowed. Go back to the browser to continue."
    case .denied: return "Denied. The browser was not let in."
    case .gone: return "This sign-in was already answered or has expired. Start again in the browser if you still need it."
    case .refused: return "This \(device) can't let browsers in to this computer."
    case .outdated: return "Update Verde on this computer to sign in browsers from your \(device)."
    case .failed: return prompt.error ?? "Couldn't load the sign-in."
    case .badLink: return "This isn't a working sign-in link. Scan the code in the browser again."
    case .notPaired: return "This \(device) isn't paired with that computer. Pair it first, or use a device that is."
    case .loading, .ask: return ""
    }
}

/// "1 browser waiting", "2 browsers signed in" or "No browsers signed in", for the computer's row.
func signInSummary(_ view: SignInView) -> String {
    func browsers(_ count: Int) -> String { "\(count) browser\(count == 1 ? "" : "s")" }
    if !view.requests.isEmpty { return "\(browsers(view.requests.count)) waiting" }
    return view.browsers.isEmpty ? "No browsers signed in" : "\(browsers(view.browsers.count)) signed in"
}

/// Permissions, last used and end of access, one line each.
func browserLines(_ browser: SignInBrowser, nowMs: Int64) -> [String] {
    let now = Date(timeIntervalSince1970: TimeInterval(nowMs) / 1000)
    return ["Permissions: \(SignInPreset.label(browser.preset))",
            browser.last_used_at_ms.map { "Last used \(agoLabel($0, nowMs))" } ?? "Not used yet",
            "Access ends \(crewExchangeTimeLabel(browser.expires_at_ms, now: now) ?? "")"]
}

private func milliseconds(_ date: Date) -> Int64 { Int64(date.timeIntervalSince1970 * 1000) }

// MARK: - The sheet over everything

/// The sign-in sheet's place in the app, and what keeps its notifications in step.
struct SignInPrompts: ViewModifier {
    let model: SignInModel?
    let hosts: HostsModel
    let lock: AppLock

    /// Waiting requests a person can see here right now.
    private var listed: [String] {
        guard let model, !lock.covered, !lock.inactive else { return [] }
        return model.hosts.flatMap { id, query in
            query.data.map { $0.state == "ready" ? $0.requests.map { signInKey(id, $0.request_id) } : [] } ?? []
        }.sorted()
    }

    func body(content: Content) -> some View {
        if let model {
            content
                .background(SignInWindow(model: model, hosts: hosts, shown: model.prompt != nil, covered: lock.covered).frame(width: 0, height: 0))
                .onChange(of: listed, initial: true) { _, keys in
                    VisibleSignIns.shared.set(keys)
                    if !keys.isEmpty { SignInNotices.remove(listed: Set(keys)) }
                }
                .onChange(of: lock.inactive) { _, inactive in
                    // Also takes away the ones whose time ran out meanwhile.
                    if !inactive { SignInNotices.remove(listed: Set(listed)) }
                }
        } else { content }
    }
}

/// The sheet has a window of its own: a request can arrive while any other sheet, picker or alert
/// is open, and SwiftUI drops a sheet presented over those. The window sits above the app and what
/// it presents, under the Live call bar and the lock shield. While the shield is up it is hidden,
/// so nothing can be answered there; it is gone when no sheet is showing.
struct SignInWindow: UIViewRepresentable {
    let model: SignInModel
    let hosts: HostsModel
    let shown: Bool
    let covered: Bool

    func makeUIView(context: Context) -> Anchor { Anchor() }
    func updateUIView(_ view: Anchor, context: Context) {
        view.model = model
        view.hosts = hosts
        view.shown = shown
        view.covered = covered
        view.refresh()
    }
    static func dismantleUIView(_ view: Anchor, coordinator: ()) { view.tearDown() }

    final class Anchor: UIView, UIAdaptivePresentationControllerDelegate {
        var model: SignInModel?
        var hosts: HostsModel?
        var shown = false
        var covered = true
        private(set) var overlay: UIWindow?
        private var controller: UIHostingController<SignInSheetHost>?
        private var leaving = false
        /// Counts how often the sheet came in front of a person.
        private var showing = 0

        override func didMoveToWindow() { super.didMoveToWindow(); refresh() }

        func refresh() {
            guard let model, let hosts, let app = window, let scene = app.windowScene, !leaving else { return }
            if shown, !covered {
                if let controller {
                    guard let overlay, overlay.isHidden else { return }
                    showing += 1
                    controller.rootView = SignInSheetHost(model: model, hosts: hosts, showing: showing)
                    app.accessibilityElementsHidden = true
                    overlay.makeKeyAndVisible()
                } else { present(model, hosts, over: app, in: scene) }
            } else if shown {
                // Locked: out of sight and reach, and Allow and Deny start over with their wait afterwards.
                guard let controller, let overlay, !overlay.isHidden else { return }
                controller.rootView = SignInSheetHost(model: model, hosts: hosts, showing: nil)
                overlay.isHidden = true
                giveBack(app)
            } else if let controller, let overlay {
                guard !overlay.isHidden else { tearDown(); return }
                leaving = true
                controller.dismiss(animated: true) { [weak self] in self?.left() }
            } else { settle() }
        }

        private func present(_ model: SignInModel, _ hosts: HostsModel, over app: UIWindow, in scene: UIWindowScene) {
            let window = UIWindow(windowScene: scene)
            window.frame = scene.coordinateSpace.bounds
            window.windowLevel = .normal + 0.5
            window.overrideUserInterfaceStyle = app.traitCollection.userInterfaceStyle
            window.backgroundColor = .clear
            let root = UIViewController()
            root.view.backgroundColor = .clear
            window.rootViewController = root
            showing += 1
            let controller = UIHostingController(rootView: SignInSheetHost(model: model, hosts: hosts, showing: showing))
            controller.modalPresentationStyle = .pageSheet
            controller.sheetPresentationController?.prefersGrabberVisible = true
            controller.presentationController?.delegate = self
            overlay = window
            self.controller = controller
            // The keyboard belongs to what is under the sheet.
            app.endEditing(true)
            app.accessibilityElementsHidden = true
            window.makeKeyAndVisible()
            root.present(controller, animated: true)
        }

        /// Pulled down: the same as Close, and answers nothing.
        func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
            model?.dismiss()
            left()
        }

        private func left() {
            tearDown()
            // Another sheet may have been asked for while this one slid out.
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                shown = model?.prompt != nil
                refresh()
            }
        }

        private func giveBack(_ app: UIWindow?) {
            app?.accessibilityElementsHidden = false
            // The shield is never key, so the app's own window takes the keyboard back at once.
            app?.makeKey()
        }

        func tearDown() {
            leaving = false
            if overlay != nil { giveBack(window) }
            overlay?.isHidden = true
            overlay = nil
            controller = nil
            settle()
        }

        /// The model may offer the next request; not in the middle of a view update.
        private func settle() {
            guard let model, model.closing else { return }
            DispatchQueue.main.async { model.dismissed() }
        }
    }
}

/// Follows the model's prompt, and keeps the last one on screen while the sheet slides out.
struct SignInSheetHost: View {
    let model: SignInModel
    let hosts: HostsModel
    /// Which time it is in front of a person; nil under the lock.
    let showing: Int?

    var body: some View {
        if let prompt = model.prompt ?? model.leaving {
            SignInSheet(prompt: prompt, status: status(prompt), showing: model.prompt == nil ? nil : showing,
                        onAnswer: { model.answer($0, allow: $1, remember: $2, preset: $3) }, onRetry: { model.retry() }, onDismiss: { model.dismiss() })
                // Another request starts over: no choice, focus or half-made tap carries over to it.
                .id(prompt.key)
                .onChange(of: showing, initial: true) { _, showing in if showing != nil { model.seen() } }
        }
    }

    private func status(_ prompt: SignInPrompt) -> String? {
        guard let id = prompt.hostID, let row = hosts.row(id), row.view?.connection_notice == true else { return nil }
        return hostStatus(row)
    }
}

/// One browser's request: who and what asks, the code to compare, and Allow or Deny. Closing it answers nothing.
struct SignInSheet: View {
    let prompt: SignInPrompt
    var status: String?
    /// Which time it is in front of a person; nil when nobody can answer it.
    var showing: Int? = 1
    let onAnswer: (String, Bool, Bool, String) -> Void
    let onRetry: () -> Void
    let onDismiss: () -> Void
    @State private var preset = SignInPreset.full
    @State private var keep = true
    /// The appearance Allow and Deny were enabled for; any later one waits again.
    @State private var armed: Appearance?

    private struct Appearance: Equatable {
        let showing: Int
        let asking: Bool
    }

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            sheet(nowMs: milliseconds(context.date))
        }
        .tint(VerdeTheme.accent).font(VerdeTheme.ui()).foregroundStyle(VerdeTheme.text)
        .preferredColorScheme(AppearanceSettings.shared.resolvedScheme)
    }

    private func sheet(nowMs: Int64) -> some View {
        let phase = signInShownPhase(prompt, nowMs: nowMs)
        let appearance = showing.map { Appearance(showing: $0, asking: phase == .ask) }
        return NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Text(prompt.computer.isEmpty ? "Browser sign-in" : "Sign in to Verde on \(prompt.computer)?")
                        .font(VerdeTheme.ui(22, bold: true)).accessibilityAddTraits(.isHeader)
                        .accessibilityIdentifier("signInTitle")
                    if phase == .ask, let request = prompt.request {
                        SignInDetails(computer: prompt.computer, request: request, nowMs: nowMs)
                        SignInChoices(remember: request.remember, preset: $preset, keep: $keep).disabled(prompt.sending)
                        if let error = prompt.error { SignInMessage(text: error, color: VerdeTheme.danger) }
                    } else if phase == .loading {
                        HStack(spacing: 12) {
                            ProgressView()
                            Text(status ?? "Loading the sign-in…").foregroundStyle(VerdeTheme.muted)
                        }.frame(minHeight: 48)
                    } else { SignInMessage(text: signInMessage(phase, prompt)) }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 20).padding(.bottom, 16)
            }
            // The buttons stay in reach below it, whatever the text size.
            .safeAreaInset(edge: .bottom, spacing: 0) {
                buttons(phase, armed: appearance != nil && armed == appearance).padding(.horizontal, 20).padding(.vertical, 12).background(VerdeTheme.panel)
            }
            .background(VerdeTheme.panel)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    BarButton("Close", action: onDismiss).keyboardShortcut(.cancelAction).accessibilityIdentifier("signInClose")
                }
            }
        }
        .accessibilityAction(.escape, onDismiss)
        // The sheet can come up by itself: a tap meant for what was under it must not answer.
        .task(id: appearance) {
            armed = nil
            guard let appearance, appearance.asking else { return }
            do { try await Task.sleep(for: signInArmDelay) } catch { return }
            armed = appearance
        }
    }

    @ViewBuilder private func buttons(_ phase: SignInPhase, armed: Bool) -> some View {
        if phase == .ask, let request = prompt.request {
            HStack(spacing: 12) {
                Button("Deny") { onAnswer(request.request_id, false, false, preset.rawValue) }
                    .buttonStyle(TonalButtonStyle(tall: true)).accessibilityIdentifier("signInDeny")
                Button { onAnswer(request.request_id, true, request.remember && keep, preset.rawValue) } label: {
                    if prompt.sending { ProgressView().accessibilityLabel("Sending your answer") } else { Text("Allow") }
                }
                .buttonStyle(PrimaryButtonStyle()).accessibilityIdentifier("signInAllow")
            }
            .disabled(!armed || prompt.sending)
        } else if phase == .failed {
            Button("Try again", action: onRetry).buttonStyle(PrimaryButtonStyle()).accessibilityIdentifier("signInRetry")
        } else if phase != .loading {
            Button("Done", action: onDismiss).buttonStyle(PrimaryButtonStyle()).accessibilityIdentifier("signInDone")
        }
    }
}

/// How it went. VoiceOver reads it when it appears.
private struct SignInMessage: View {
    let text: String
    var color: Color = VerdeTheme.text
    var body: some View {
        Text(text).foregroundStyle(color).textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier("signInMessage")
            .onChange(of: text, initial: true) { _, text in UIAccessibility.post(notification: .announcement, argument: text) }
    }
}

private struct SignInDetails: View {
    let computer: String
    let request: SignInRequest
    let nowMs: Int64

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            detail("Browser", request.browser)
            if !computer.isEmpty { detail("Computer", computer) }
            detail("Asked by", signInPerson(request))
            detail("Address", request.requester_address)
        }
        VStack(spacing: 8) {
            Text(request.match_code).font(VerdeTheme.mono(40)).fontWeight(.semibold).tracking(6)
                .lineLimit(1).minimumScaleFactor(0.4)
                .accessibilityLabel("Code \(spokenCode(request.match_code))").accessibilityIdentifier("signInCode")
            Text("Allow it only if the browser shows this code.").multilineTextAlignment(.center)
            Text("Expires in \(signInTimeLeft(request.expires_at_ms, nowMs))").font(VerdeTheme.ui(13)).foregroundStyle(VerdeTheme.muted)
        }
        .frame(maxWidth: .infinity).padding(16)
        .background(VerdeTheme.background, in: RoundedRectangle(cornerRadius: 12))
    }

    private func detail(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label).font(VerdeTheme.ui(13)).foregroundStyle(VerdeTheme.muted)
            Text(value).font(VerdeTheme.ui(16)).textSelection(.enabled)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}

private struct SignInChoices: View {
    /// Only a browser that asked for it can be kept signed in.
    let remember: Bool
    @Binding var preset: SignInPreset
    @Binding var keep: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            SectionTitle("Permissions")
            ForEach(SignInPreset.allCases) { option in
                Button { preset = option } label: {
                    HStack(spacing: 12) {
                        Image(systemName: preset == option ? "largecircle.fill.circle" : "circle")
                            .foregroundStyle(preset == option ? VerdeTheme.accent : VerdeTheme.subtle)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(option.label).font(VerdeTheme.ui(16))
                            Text(option.detail).font(VerdeTheme.ui(13)).foregroundStyle(VerdeTheme.muted)
                        }
                        Spacer(minLength: 0)
                    }
                    .multilineTextAlignment(.leading)
                    .padding(.vertical, 6).frame(minHeight: 48).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("\(option.label), \(option.detail)")
                .accessibilityAddTraits(preset == option ? [.isButton, .isSelected] : .isButton)
                .accessibilityAction { preset = option }
                .accessibilityIdentifier("signInPreset-\(option.rawValue)")
            }
        }
        if remember {
            Toggle(isOn: $keep) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Keep it signed in for 30 days").font(VerdeTheme.ui(16))
                    Text("When off, 8 hours.").font(VerdeTheme.ui(13)).foregroundStyle(VerdeTheme.muted)
                }
            }
            .frame(minHeight: 48).accessibilityIdentifier("signInKeep")
        } else {
            Text("It stays signed in for 8 hours.").font(VerdeTheme.ui(13)).foregroundStyle(VerdeTheme.muted)
        }
    }
}

// MARK: - Devices > a computer > Browser sign-in

/// A computer's way into `BrowserSignInScreen`, under its row in Devices. Absent where browser
/// sign-in isn't supported or this phone may not approve.
struct BrowserSignInLink: View {
    let hostID: String
    let computer: String
    @Environment(SignInModel.self) private var model: SignInModel?

    var body: some View {
        if let model, let view = model.view(hostID), view.available {
            NavigationLink { BrowserSignInScreen(model: model, hostID: hostID, computer: computer) } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Browser sign-in").font(VerdeTheme.ui(16))
                    Text(signInSummary(view)).font(VerdeTheme.ui(13))
                        .foregroundStyle(view.requests.isEmpty ? VerdeTheme.muted : VerdeTheme.accent)
                }.frame(minHeight: 44)
            }
            .accessibilityLabel("Browser sign-in on \(computer), \(signInSummary(view))")
            .accessibilityIdentifier("browser-sign-in-\(hostID)")
        }
    }
}

/// Who waits, and who is signed in.
struct BrowserSignInScreen: View {
    let model: SignInModel
    let hostID: String
    let computer: String
    @State private var removing: SignInBrowser?
    @State private var scanning = false
    @State private var cameraNotice: String?

    var body: some View {
        TimelineView(.periodic(from: .now, by: model.view(hostID)?.requests.isEmpty == false ? 1 : 30)) { context in
            List { rows(model.view(hostID), nowMs: milliseconds(context.date)) }
                .headerProminence(.increased)
                .listStyle(.plain).scrollContentBackground(.hidden)
        }
        .modifier(ReadableListWidth())
        .background(VerdeTheme.background)
        .navigationTitle("Browser sign-in").navigationBarTitleDisplayMode(.inline)
        .alert(removing.map { "Remove \($0.label)?" } ?? "", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
               presenting: removing) { browser in
            Button("Remove", role: .destructive) { model.revoke(hostID, deviceID: browser.device_id) }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("It is signed out of \(computer) right away and has to ask again to come back.")
        }
        .onChange(of: model.view(hostID)?.browsers.map(\.device_id)) { _, ids in
            if let shown = removing, ids?.contains(shown.device_id) != true { removing = nil }
        }
        .accessibleSheet(isPresented: $scanning) {
            NavigationStack {
                PairingScanner { value in
                    scanning = false
                    model.open(.link(value.trimmingCharacters(in: .whitespacesAndNewlines)))
                } failed: {
                    scanning = false
                    cameraNotice = "The camera isn't available. Scan the code with the Camera app instead."
                }
                .ignoresSafeArea(edges: .bottom)
                .navigationTitle("Scan the code in the browser").navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .cancellationAction) { BarButton("Cancel") { scanning = false } } }
            }
        }
    }

    @ViewBuilder private func rows(_ view: SignInView?, nowMs: Int64) -> some View {
        Section { Text(computer).font(VerdeTheme.ui(16, bold: true)).accessibilityAddTraits(.isHeader) }
        if let view, view.available {
            if view.state == "failed" {
                Section {
                    SignInMessage(text: view.error?.message ?? "Couldn't load browser sign-ins.", color: VerdeTheme.danger)
                    Button("Try again") { model.refresh(hostID) }.frame(minHeight: 44)
                }
            }
            TitledSection("Waiting") {
                if view.requests.isEmpty { Text("No browser is waiting.").foregroundStyle(VerdeTheme.muted) }
                ForEach(view.requests, id: \.request_id) { request in
                    WaitingRow(request: request, nowMs: nowMs) { model.open(.request(host: hostID, id: request.request_id)) }
                }
                Button { Task { await scan() } } label: { Label("Scan QR code", systemImage: "qrcode.viewfinder") }
                    .buttonStyle(TonalButtonStyle()).listRowSeparator(.hidden).accessibilityIdentifier("signInScan")
                if let cameraNotice { SignInMessage(text: cameraNotice, color: VerdeTheme.danger) }
            }
            TitledSection("Signed-in browsers") {
                if let notice = model.notices[hostID] { SignInMessage(text: notice, color: VerdeTheme.danger) }
                if view.browsers.isEmpty { Text("No browsers signed in.").foregroundStyle(VerdeTheme.muted) }
                ForEach(view.browsers, id: \.device_id) { browser in
                    BrowserRow(browser: browser, nowMs: nowMs, busy: view.busy_ids.contains(browser.device_id)) { removing = browser }
                }
            }
        } else if let view, view.state != "loading" {
            SignInMessage(text: signInMessage(view.state == "unsupported" ? .outdated : .refused, SignInPrompt()))
        } else { ProgressView().accessibilityLabel("Loading") }
    }

    private func scan() async {
        cameraNotice = nil
        switch await QRScan.prepare() {
        case .ready: scanning = true
        case .denied: cameraNotice = "Camera access is off. Allow it in Settings, or scan the code with the Camera app."
        case .unsupported: cameraNotice = "The camera isn't available. Scan the code with the Camera app instead."
        }
    }
}

private struct WaitingRow: View {
    let request: SignInRequest
    let nowMs: Int64
    let onOpen: () -> Void

    var body: some View {
        Button(action: onOpen) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(request.browser).font(VerdeTheme.ui(16))
                    Text(signInPerson(request)).font(VerdeTheme.ui(13)).foregroundStyle(VerdeTheme.muted)
                    Text("Expires in \(signInTimeLeft(request.expires_at_ms, nowMs))").font(VerdeTheme.ui(13)).foregroundStyle(VerdeTheme.muted)
                }
                Spacer(minLength: 4)
                Text(request.match_code).font(VerdeTheme.mono(20)).fontWeight(.semibold).tracking(2).lineLimit(1).minimumScaleFactor(0.6)
                Image(systemName: "chevron.right").font(.system(size: 13, weight: .semibold)).foregroundStyle(VerdeTheme.subtle)
            }
            .frame(minHeight: 56).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityAddTraits(.isButton)
        .accessibilityLabel("\(request.browser), \(signInPerson(request)), code \(spokenCode(request.match_code))")
        .accessibilityHint("Shows the request")
        .accessibilityAction { onOpen() }
        .accessibilityIdentifier("sign-in-request-\(request.request_id)")
    }
}

private struct BrowserRow: View {
    let browser: SignInBrowser
    let nowMs: Int64
    let busy: Bool
    let onRemove: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(browser.label).font(VerdeTheme.ui(16))
                ForEach(browserLines(browser, nowMs: nowMs), id: \.self) { line in
                    Text(line).font(VerdeTheme.ui(13)).foregroundStyle(VerdeTheme.muted)
                }
            }
            .textSelection(.enabled)
            .accessibilityElement(children: .combine)
            Spacer(minLength: 4)
            if busy { ProgressView().accessibilityLabel("Removing \(browser.label)") }
            else {
                Button(action: onRemove) {
                    Text("Remove").foregroundStyle(VerdeTheme.danger).frame(minHeight: 44).contentShape(Rectangle())
                }
                .buttonStyle(.borderless).accessibilityLabel("Remove \(browser.label)")
                .accessibilityIdentifier("remove-browser-\(browser.device_id)")
            }
        }
        .frame(minHeight: 56)
    }
}
