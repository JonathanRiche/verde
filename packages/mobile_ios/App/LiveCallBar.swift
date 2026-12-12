import Observation
import SwiftUI
import UIKit

/// What the Live pill shows, shared by the call bar over the app and the Companion sheet.
@MainActor @Observable
final class LivePillState {
    var captionsShown = true
    var transcriptFrame: CGRect?
    /// The Companion sheet shows the full Live view instead of the conversation.
    var expanded = false
    /// Asks an open Companion sheet to close its own sheets (and then open voice settings).
    private(set) var sheetRequest: LiveSheetRequest?

    func closeSheetChildren() { sheetRequest = LiveSheetRequest(id: (sheetRequest?.id ?? 0) + 1, voiceSettings: false) }
    func openVoiceSettings() { sheetRequest = LiveSheetRequest(id: (sheetRequest?.id ?? 0) + 1, voiceSettings: true) }
}

struct LiveSheetRequest: Equatable, Sendable {
    let id: Int
    let voiceSettings: Bool
}

/// Where a tap on the call bar leads.
enum LiveBarTarget: Sendable { case fullView, voiceSettings }

/// What the target opens over once nothing else covers it.
enum LiveBarBase: Sendable {
    /// Already showing; nothing more to do.
    case handled
    /// The app's main content (the companion's screen opens, or settings is presented next).
    case app
    /// The companion's full-size screen is on top; its own sheets present from the app.
    case companionScreen
}

/// Measure after UIKit attaches and places the hosting view. SwiftUI's global origin can
/// still be relative to the centre of a detached hosting view during the first layout.
struct LiveWindowFrame: UIViewRepresentable {
    let report: (CGRect) -> Void

    func makeUIView(context: Context) -> Marker { Marker() }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: Marker, context: Context) -> CGSize? {
        proposal.replacingUnspecifiedDimensions(by: .zero)
    }

    func updateUIView(_ view: Marker, context: Context) {
        view.report = report
        view.measureAfterLayout()
    }

    static func dismantleUIView(_ view: Marker, coordinator: ()) {
        // A queued measurement must not publish again after its screen disappears.
        view.report = nil
    }

    final class Marker: UIView {
        var report: ((CGRect) -> Void)?
        private var scheduled = false

        override func didMoveToWindow() { super.didMoveToWindow(); measureAfterLayout() }
        override func layoutSubviews() { super.layoutSubviews(); measureAfterLayout() }
        override var center: CGPoint {
            didSet { if center != oldValue { measureAfterLayout() } }
        }

        func measureAfterLayout() {
            guard !scheduled, window != nil else { return }
            scheduled = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                scheduled = false
                guard let window = self.window else { return }
                report?(convert(bounds, to: window))
            }
        }
    }
}

private struct LiveTranscriptAnchor: View {
    @Environment(LivePillState.self) private var pill: LivePillState?

    var body: some View {
        if let pill {
            LiveWindowFrame { frame in
                if pill.transcriptFrame != frame { pill.transcriptFrame = frame }
            }
            .allowsHitTesting(false)
        }
    }
}

extension View {
    func liveTranscriptAnchor() -> some View {
        background(LiveTranscriptAnchor())
    }
}

/// The call bar: the pill and captions while a call connects or runs, or why it stopped.
struct LiveCallBarContent: View {
    let live: LiveVoice
    let companion: CompanionModel
    @Bindable var pill: LivePillState
    let companionOnTop: Bool
    let open: (LiveBarTarget) -> Void
    /// The bar's frame in its window, for touch routing only.
    let onFrame: (CGRect) -> Void

    private var needsTranscript: Bool { live.active && companionOnTop && !pill.expanded }

    var body: some View {
        Group {
            if needsTranscript {
                if let pane = pill.transcriptFrame, !pane.isEmpty, pane.minX >= -0.5, pane.minY >= 0, pane.height >= 60 {
                    bar(in: pane)
                        .frame(width: pane.width, height: pane.height, alignment: .top)
                        .clipped()
                        .offset(x: pane.minX, y: pane.minY)
                        .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity, alignment: .topLeading)
                        .ignoresSafeArea()
                } else {
                    // The window's safe-area fallback would cover the companion header.
                    Color.clear.allowsHitTesting(false).onAppear { onFrame(.null) }
                }
            } else {
                bar(in: nil)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                    .ignoresSafeArea(.keyboard)
            }
        }
        .preferredColorScheme(AppearanceSettings.shared.scheme)
        .tint(VerdeTheme.accent)
        .foregroundStyle(VerdeTheme.text)
        .font(VerdeTheme.ui())
        .onChange(of: live.failure) { _, failure in
            if let failure { UIAccessibility.post(notification: .announcement, argument: "Live voice stopped. \(failure)") }
        }
    }

    private func bar(in pane: CGRect?) -> some View {
        let entry = companion.active
        return VStack(spacing: 0) {
            if live.active {
                LivePill(live: live, appearance: entry?.appearance ?? CompanionAppearance(), name: entry?.name ?? "Companion",
                         captionsShown: $pill.captionsShown, roomForCaptions: (pane?.height ?? .infinity) >= 130, expand: { open(.fullView) },
                         openSettings: { open(.voiceSettings) })
            } else if live.failure != nil, live.failureNeedsSetup {
                LiveSetupCard(setup: { live.dismissFailure(); open(.voiceSettings) }, close: { live.dismissFailure() })
                    .shadow(color: .black.opacity(0.2), radius: 8, y: 4)
                    .padding(.horizontal, 12)
            } else if let failure = live.failure {
                LiveFailureBar(message: failure, needsSetup: live.failureNeedsSetup, retry: { Task { await live.start() } },
                               setup: { live.dismissFailure(); open(.voiceSettings) }, close: { live.dismissFailure() })
            }
        }
        .padding(.top, 4)
        .background(LiveWindowFrame { rect in
            // A measurement can arrive one turn after a change of anchor.
            guard (pane != nil) == needsTranscript, pane == nil || pane == pill.transcriptFrame else { return }
            onFrame(pane.map { rect.intersection($0) } ?? rect)
        }.allowsHitTesting(false))
    }
}

/// S33: the one needs-setup card, the same title, copy, amber outline and buttons as Android.
let liveSetupTitle = "Live voice needs setup"
let liveSetupBody = "Live voice needs an API key for a voice provider. Add one in Companion settings."

struct LiveSetupCard: View {
    let setup: () -> Void
    let close: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(liveSetupTitle).font(VerdeTheme.ui(15, bold: true)).accessibilityAddTraits(.isHeader)
            Text(liveSetupBody).font(VerdeTheme.ui(13)).foregroundStyle(VerdeTheme.text)
                .fixedSize(horizontal: false, vertical: true)
            // S46: inline labels stay on one line. Stacked actions reserve two centered
            // lines each so larger text can wrap while both buttons keep the same height.
            // The 360-point pane leaves 312 points here after card margins. Tighter inline
            // padding lets the default labels fit; larger text still gets full-width actions.
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    notNow(fullWidth: false)
                    openSettings(fullWidth: false)
                }.fixedSize()
                VStack(spacing: 8) {
                    openSettings(fullWidth: true)
                    notNow(fullWidth: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
            .fixedSize(horizontal: false, vertical: true)
        }
        .padding(12)
        .frame(maxWidth: 420, alignment: .leading)
        .background(VerdeTheme.panel, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(VerdeTheme.warning, lineWidth: 1.5))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("live-setup")
    }

    private func notNow(fullWidth: Bool) -> some View {
        Button(action: close) { actionLabel("Not now", fullWidth: fullWidth) }
            .buttonStyle(TonalButtonStyle(fullWidth: fullWidth, horizontalPadding: fullWidth ? 16 : 6))
    }

    private func openSettings(fullWidth: Bool) -> some View {
        Button(action: setup) { actionLabel("Open Companion settings", fullWidth: fullWidth) }
            .buttonStyle(PrimaryButtonStyle(fullWidth: fullWidth, horizontalPadding: fullWidth ? 16 : 6))
            .accessibilityHint("Add a live voice provider key.")
    }

    private func actionLabel(_ title: LocalizedStringKey, fullWidth: Bool) -> some View {
        // Reserve the same two-line height, but center a shorter label within it.
        Text(title).lineLimit(fullWidth ? 2 : 1, reservesSpace: fullWidth).hidden()
            .overlay { Text(title).lineLimit(fullWidth ? 2 : 1) }
    }
}

/// A call that failed: the reason, Try again and Close.
private struct LiveFailureBar: View {
    let message: String
    let needsSetup: Bool
    let retry: () -> Void
    let setup: () -> Void
    let close: () -> Void

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(VerdeTheme.warning)
                .padding(.leading, 8)
                .accessibilityHidden(true)
            Text(message).font(VerdeTheme.ui(13)).lineLimit(3)
                .frame(maxWidth: .infinity, alignment: .leading)
                .textSelection(.enabled)
            Button(action: needsSetup ? setup : retry) {
                Text(needsSetup ? "Open Companion settings" : "Try again").font(VerdeTheme.ui(13, bold: true))
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 10).frame(minHeight: 44)
                    .background(VerdeTheme.accent.opacity(0.19), in: Capsule())
                    .overlay(Capsule().stroke(VerdeTheme.accent))
            }
            .buttonStyle(.plain)
            .foregroundStyle(VerdeTheme.accent)
            .accessibilityHint(needsSetup ? "Add a live voice provider key." : "Starts the live conversation again.")
            Button(action: close) {
                Image(systemName: "xmark").font(.system(size: 16, weight: .semibold)).foregroundStyle(VerdeTheme.muted)
                    .frame(width: 44, height: 44)
                    .background(VerdeTheme.panel, in: Circle())
                    .overlay(Circle().stroke(VerdeTheme.border))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Close")
        }
        .padding(6)
        .background(VerdeTheme.alternate, in: RoundedRectangle(cornerRadius: 26))
        .overlay(RoundedRectangle(cornerRadius: 26).stroke(VerdeTheme.border))
        .shadow(color: .black.opacity(0.25), radius: 8, y: 4)
        .frame(maxWidth: 420)
        .padding(.horizontal, 12)
    }
}

/*
 * Shows the call bar in its own window over everything in the app (sheets, alerts, menus) and
 * under the lock shield (`.alert + 1`); it hides while the shield covers the app. The window is
 * never key, so the keyboard and focus stay in the app, and only the bar itself takes touches.
 * The app and presented sheets retain their original safe areas and layout.
 */
struct LiveCallBar: UIViewRepresentable {
    let live: LiveVoice
    let companion: CompanionModel
    let pill: LivePillState
    let companionOnTop: Bool
    /// A call is connecting, live or failed.
    let call: Bool
    /// The lock shield covers the app.
    let covered: Bool
    /// Closes what the app tracks over the target and reports what it opens over.
    let prepare: (LiveBarTarget) -> LiveBarBase
    /// Opens the target once nothing covers its base.
    let present: (LiveBarTarget, LiveBarBase) -> Void

    func makeUIView(context: Context) -> Anchor { Anchor() }

    func updateUIView(_ view: Anchor, context: Context) {
        view.prepare = prepare
        view.present = present
        view.content = LiveCallBarContent(live: live, companion: companion, pill: pill, companionOnTop: companionOnTop,
                                          open: { [weak view] target in view?.open(target) },
                                          onFrame: { [weak view] frame in view?.barMoved(frame) })
        view.call = call
        view.covered = covered
        view.refresh()
    }

    static func dismantleUIView(_ view: Anchor, coordinator: ()) { view.tearDown() }

    final class Anchor: UIView {
        var content: LiveCallBarContent?
        var call = false
        var covered = true
        var prepare: ((LiveBarTarget) -> LiveBarBase)?
        var present: ((LiveBarTarget, LiveBarBase) -> Void)?
        private(set) var bar: LiveCallBarWindow?
        private var controller: UIHostingController<LiveCallBarContent>?
        private var settle: Task<Void, Never>?

        override func didMoveToWindow() { super.didMoveToWindow(); refresh() }

        func refresh() {
            guard let content, let host = window, let scene = host.windowScene else { return }
            if call {
                if let controller {
                    controller.rootView = content
                } else {
                    let overlay = LiveCallBarWindow(windowScene: scene)
                    overlay.frame = scene.coordinateSpace.bounds
                    // Above the app window and everything it presents; the lock shield is higher.
                    overlay.windowLevel = .normal + 1
                    overlay.backgroundColor = .clear
                    overlay.accessibilityViewIsModal = false
                    let controller = UIHostingController(rootView: content)
                    overlay.rootViewController = controller
                    controller.view.frame = overlay.bounds
                    controller.view.backgroundColor = .clear
                    bar = overlay
                    self.controller = controller
                }
                // Never makeKey: the app window keeps the keyboard and focus.
                bar?.isHidden = covered
            } else {
                controller?.rootView = content
                bar?.isHidden = true
                bar?.touchRect = .null
            }
        }

        func barMoved(_ frame: CGRect) {
            bar?.touchRect = frame
        }

        /// Opens the full view or voice settings: closes what the app tracks over it, waits for
        /// those sheets to go, then presents. Something the app doesn't track (a picker or share
        /// sheet) is left alone, since dismissing it from UIKit can leave SwiftUI's presentation
        /// state out of step; the bar's own controls keep working over it meanwhile.
        func open(_ target: LiveBarTarget) {
            guard let base = prepare?(target), base != .handled else { return }
            settle?.cancel()
            settle = Task { [weak self] in
                for _ in 0..<30 {
                    guard let self, let root = self.window?.rootViewController else { return }
                    let presenter: UIViewController = root
                    guard presenter.presentedViewController != nil else {
                        self.present?(target, base)
                        return
                    }
                    try? await Task.sleep(for: .milliseconds(50))
                    if Task.isCancelled { return }
                }
            }
        }

        func tearDown() {
            settle?.cancel()
            bar?.isHidden = true
            bar = nil
            controller = nil
        }
    }
}

/// A window that takes touches only on the call bar and never becomes key.
final class LiveCallBarWindow: UIWindow {
    /// The bar in window coordinates; touches anywhere else go to the app below.
    var touchRect: CGRect = .null

    override var canBecomeKey: Bool { false }

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        guard touchRect.contains(point) else { return nil }
        return super.hitTest(point, with: event)
    }
}
