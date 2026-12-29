import SwiftUI
import UIKit

/// Plays approval haptics. Tests replace `perform` to record them.
@MainActor
enum ApprovalHaptics {
    static var perform: (ApprovalFeedback) -> Void = { feedback in
        let generator = UINotificationFeedbackGenerator()
        generator.notificationOccurred(feedback == .confirm ? .success : .warning)
    }
}

/// Posts VoiceOver announcements (no-op when VoiceOver is off). Tests replace `post`.
@MainActor
enum ApprovalAnnouncer {
    static var post: (ApprovalAnnouncement) -> Void = { announcement in
        guard UIAccessibility.isVoiceOverRunning else { return }
        let text = NSAttributedString(string: announcement.text, attributes: [
            .accessibilitySpeechAnnouncementPriority: announcement.urgent ? UIAccessibilityPriority.high : UIAccessibilityPriority.default,
        ])
        UIAccessibility.post(notification: .announcement, argument: text)
    }
}

/// How many lines stay hidden when a text shows `limit`, from the heights of all of it, of one line
/// and of two. Nil while nothing is measured.
func hiddenLines(all: CGFloat, one: CGFloat, two: CGFloat, limit: Int) -> Int? {
    guard all > 0, one > 0, two > one else { return nil }
    return max(0, Int(((all - one) / (two - one)).rounded()) + 1 - limit)
}

/// The button under a text that shows `limit` lines, or nil when nothing is hidden. Until the text
/// is measured a long one is taken for cut, so a cut is never without its sign.
func moreLinesLabel(_ text: String, hidden: Int?, limit: Int, opened: Bool) -> String? {
    guard let hidden else {
        let long = text.utf8.count > 40 * limit || text.utf8.reduce(1) { $0 + ($1 == 10 ? 1 : 0) } > limit
        return long ? (opened ? "Show less" : "Show all") : nil
    }
    if hidden == 0 { return nil }
    return opened ? "Show less" : "\(hidden) more \(hidden == 1 ? "line" : "lines") · Show all"
}

/// A text of a request in a few lines. A cut one says how much is hidden, and one tap opens it.
struct CutText: View {
    let text: String
    var styled: AttributedString?
    var font: Font = VerdeTheme.ui(13)
    var color: Color = .primary
    let limit: Int
    let key: String
    let disclosure: DisclosureStore
    @State private var all: CGFloat = 0
    @State private var one: CGFloat = 0
    @State private var two: CGFloat = 0

    private var content: Text { styled.map { Text($0) } ?? Text(verbatim: text) }

    private func measured(_ text: Text, _ report: @escaping (CGFloat) -> Void) -> some View {
        text.font(font).fixedSize(horizontal: false, vertical: true)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { report($0) }
    }

    var body: some View {
        let opened = disclosure.flag(key)
        VStack(alignment: .leading, spacing: 0) {
            content.font(font).foregroundStyle(color).textSelection(.enabled)
                .lineLimit(opened ? nil : limit)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(alignment: .topLeading) {
                    ZStack(alignment: .topLeading) {
                        measured(content) { all = $0 }
                        measured(Text(verbatim: "X")) { one = $0 }
                        measured(Text(verbatim: "X\nX")) { two = $0 }
                    }
                    .opacity(0).accessibilityHidden(true).allowsHitTesting(false)
                }
            if let label = moreLinesLabel(text, hidden: hiddenLines(all: all, one: one, two: two, limit: limit), limit: limit, opened: opened) {
                Button { disclosure.toggle(key) } label: { TargetText(label) }
                    .font(VerdeTheme.ui(13, bold: true)).foregroundStyle(VerdeTheme.accent).buttonStyle(.plain)
            }
        }
    }
}

/// A change's lines, tinted like the app's diffs. Every character stays as it is.
func approvalChangeText(_ text: String) -> AttributedString {
    var out = AttributedString()
    for (index, line) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
        var part = AttributedString((index == 0 ? "" : "\n") + String(line))
        if line.hasPrefix("+"), !line.hasPrefix("+++ ") { part.backgroundColor = changeBackground(.add) }
        else if line.hasPrefix("-"), !line.hasPrefix("--- ") { part.backgroundColor = changeBackground(.remove) }
        out += part
    }
    return out
}

/// What the request asks: first what will run, then what Verde notes, then the agent's own words
/// under its name, never in place of the command.
private struct ApprovalRequestParts: View {
    let request: ChatApprovalRequest
    let key: String
    let disclosure: DisclosureStore

    var body: some View {
        let question = request.kind == "question"
        if question { Text(verbatim: "\(request.speaker) says:").font(VerdeTheme.ui(13)).foregroundStyle(VerdeTheme.muted) }
        if !request.text.isEmpty {
            CutText(text: request.text, styled: request.kind == "file_change" ? approvalChangeText(request.text) : nil,
                    font: question ? VerdeTheme.ui(14) : VerdeTheme.mono(), limit: 6, key: key + ":text", disclosure: disclosure)
                .padding(.horizontal, 10).padding(.vertical, 8)
                .background(VerdeTheme.alternate, in: RoundedRectangle(cornerRadius: 8))
        }
        ForEach(Array(request.warnings.enumerated()), id: \.offset) { index, line in
            CutText(text: line, color: VerdeTheme.warning, limit: 4, key: key + ":warning\(index)", disclosure: disclosure)
        }
        ForEach(Array(request.notes.enumerated()), id: \.offset) { index, line in
            CutText(text: line, color: VerdeTheme.muted, limit: 4, key: key + ":note\(index)", disclosure: disclosure)
        }
        if let says = request.says {
            CutText(text: "\(request.speaker) says: \(says)", color: VerdeTheme.muted, limit: 4, key: key + ":says", disclosure: disclosure)
        }
        if let rest = request.rest {
            CutText(text: "\(rest.label): \(rest.text)", color: VerdeTheme.muted, limit: 6, key: key + ":rest", disclosure: disclosure)
        }
    }
}

func approvalTitle(_ approval: ChatApproval) -> String {
    approval.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Permission required" : approval.title
}

/// D-09's `approval` renderer: decide inline, with state from the core receipt.
struct ApprovalCard: View {
    let approval: ChatApproval
    let controller: ApprovalController
    let disclosure: DisclosureStore
    @State private var lastPhase: ApprovalPhase?
    @State private var copyFailed = false

    var body: some View {
        let phase = approvalPhase(approval, controller.local)
        let title = approvalTitle(approval)
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Circle().fill(VerdeTheme.warning).frame(width: 9, height: 9).accessibilityHidden(true)
                // One title: the request's own, else "Permission required".
                Text(title).font(.subheadline.weight(.semibold))
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityLabel("Approval required: \(title)")
                    .accessibilityAddTraits(.isHeader)
                // S12: Copy request is a 44-point icon button in the card header.
                if !(approval.request?.text ?? approval.body).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    CopyIconButton(label: "Copy request") { copy(); return nil }
                }
            }
            if let request = approval.request {
                ApprovalRequestParts(request: request, key: "approval:\(approval.key)", disclosure: disclosure)
            } else {
                let preview = approvalPreview(approval)
                ApprovalSummary(preview: preview, key: "approval:\(approval.key)", disclosure: disclosure)
                ApprovalDetails(approval: approval, preview: preview, disclosure: disclosure)
            }
            if copyFailed { Text("Could not copy the text of this request. Try again.").font(VerdeTheme.ui(13)).foregroundStyle(VerdeTheme.danger) }
            if let text = phaseText(phase) {
                HStack(spacing: 8) {
                    if case .sending = phase { ProgressView().controlSize(.mini) }
                    Text(text) .font(VerdeTheme.ui(13)).foregroundStyle(phase.isFailed ? VerdeTheme.danger : VerdeTheme.muted)
                }
                .accessibilityElement(children: .combine)
            }
            if phase != .stale && !phase.isSent {
                let sending: ApprovalDecision? = { if case .sending(let d) = phase { return d }; return nil }()
                if let rest = approval.request?.rest {
                    AllowRestButton(key: approval.key, title: title, rest: rest, sending: sending, enabled: phase.canDecide) {
                        decide(.approveRest)
                    }
                }
                // S37: Deny and Approve share one height at every text size.
                HStack(spacing: 8) {
                    Button { decide(.deny) } label: { Text(sending == .deny ? "Denying…" : "Deny").frame(maxHeight: .infinity) }
                        .buttonStyle(TonalButtonStyle(tall: true))
                        .accessibilityLabel("Deny: \(title)")
                    Button { decide(.approve) } label: { Text(sending == .approve ? "Approving…" : "Approve").frame(maxHeight: .infinity) }
                        .buttonStyle(PrimaryButtonStyle())
                        .accessibilityLabel("Approve: \(title)")
                }
                .fixedSize(horizontal: false, vertical: true)
                .disabled(!phase.canDecide)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(VerdeTheme.assistant, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(VerdeTheme.warning))
        .accessibilityIdentifier("approval-card")
        .onAppear {
            // Announced once when the card appears.
            if lastPhase == nil { ApprovalAnnouncer.post(ApprovalAnnouncement(text: "Approval required: \(title)", urgent: false)) }
            lastPhase = phase
        }
        .onChange(of: phase) { previous, next in
            if let feedback = phaseFeedback(from: previous, to: next) { ApprovalHaptics.perform(feedback) }
            if let announcement = phaseAnnouncement(from: previous, to: next) { ApprovalAnnouncer.post(announcement) }
            lastPhase = next
        }
    }

    private func copy() {
        copyFailed = false
        Task {
            let text = await controller.realText(approval)
            if let text { UIPasteboard.general.string = text }
            copyFailed = text == nil
        }
    }

    private func decide(_ decision: ApprovalDecision) {
        if controller.decide(approval, decision) { ApprovalHaptics.perform(tapFeedback(decision)) }
    }
}

/// Renders "Allow the rest of this turn" above Deny / Approve and ignores taps
/// for its first 0.7 s on screen, counted from when the button appears.
private struct AllowRestButton: View {
    let key: String
    let title: String
    let rest: ChatApprovalRequestRest
    let sending: ApprovalDecision?
    let enabled: Bool
    let onTap: () -> Void
    @State private var ready = false

    var body: some View {
        let restLabel = sending == .approveRest ? "Allowing…" : rest.label
        Button {
            guard ready else { return }
            onTap()
        } label: {
            Text(restLabel).frame(maxWidth: .infinity, minHeight: 44)
        }
        .buttonStyle(TonalButtonStyle(tall: true))
        .accessibilityLabel("\(rest.label): \(title)")
        .accessibilityIdentifier("approval-allow-rest")
        .disabled(!enabled)
        .task(id: "\(key):\(rest.offer)") {
            ready = false
            try? await Task.sleep(for: .milliseconds(700))
            if !Task.isCancelled { ready = true }
        }
    }
}

private struct ApprovalSummary: View {
    let preview: ApprovalPreview
    let key: String
    let disclosure: DisclosureStore
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private func changeLines(wrap: Bool) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(preview.changes.enumerated()), id: \.offset) { _, line in
                Text(changePrefix(line.kind) + line.text).font(VerdeTheme.mono())
                    .fixedSize(horizontal: !wrap, vertical: true)
                    .frame(maxWidth: wrap ? .infinity : nil, alignment: .leading)
                    .foregroundStyle(line.kind == .hunk ? Color.secondary : Color.primary)
                    .padding(.horizontal, 10)
                    .background(changeBackground(line.kind))
            }
            if preview.changesTruncated { Text("…").font(VerdeTheme.mono()).foregroundStyle(.secondary).padding(.horizontal, 10) }
        }
        .padding(.vertical, 6)
    }

    var body: some View {
        if preview.tool != nil || preview.path != nil {
            HStack(spacing: 6) {
                if let tool = preview.tool {
                    Text(tool).font(.caption2.weight(.medium)).padding(.horizontal, 6).padding(.vertical, 2)
                        .background(Color.accentColor.opacity(0.15), in: RoundedRectangle(cornerRadius: 6))
                }
                // Host paths stay abstract on the phone: the file name here, the full request in details.
                if let path = preview.path {
                    Text(basename(path)).font(VerdeTheme.mono()).lineLimit(1)
                        .accessibilityLabel("File \(basename(path))")
                }
            }
        }
        if let reason = preview.reason { CutText(text: reason, limit: 4, key: key + ":reason", disclosure: disclosure) }
        if let command = preview.command {
            CutText(text: "$ \(command)", font: VerdeTheme.mono(), limit: 6, key: key + ":command", disclosure: disclosure)
                .padding(.horizontal, 10).padding(.vertical, 8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(VerdeTheme.alternate, in: RoundedRectangle(cornerRadius: 8))
        }
        if !preview.changes.isEmpty {
            // Plain request text, and everything at the accessibility sizes, wraps; only a diff
            // keeps its lines whole and scrolls sideways (U1: the request was one clipped line).
            let wrap = dynamicTypeSize.isAccessibilitySize || !preview.changes.contains { $0.kind == .add || $0.kind == .remove }
            Group {
                if wrap { changeLines(wrap: true) } else { ScrollView(.horizontal, showsIndicators: false) { changeLines(wrap: false) } }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(VerdeTheme.alternate, in: RoundedRectangle(cornerRadius: 8))
        }
    }
}

func changePrefix(_ kind: PreviewKind) -> String {
    switch kind {
    case .add: return "+ "
    case .remove: return "− "
    case .hunk: return ""
    case .context: return "  "
    }
}

private func changeBackground(_ kind: PreviewKind) -> Color {
    switch kind {
    case .add: return addColor.opacity(0.18)
    case .remove: return deleteColor.opacity(0.18)
    default: return .clear
    }
}

private let detailLines = 40

private struct ApprovalDetails: View {
    let approval: ChatApproval
    let preview: ApprovalPreview
    let disclosure: DisclosureStore

    var body: some View {
        if !approval.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            // Without a structured summary the raw request *is* the summary, so it starts open.
            let structured = preview.command != nil || !preview.changes.isEmpty || preview.tool != nil
            let key = "approval:\(approval.key)"
            let expanded = disclosure.flag(key, !structured)
            let all = disclosure.flag(key + ":all")
            VStack(alignment: .leading, spacing: 4) {
                if structured {
                    Button { disclosure.toggle(key, !structured) } label: {
                        HStack(spacing: 6) {
                            Text(expanded ? "Hide full request" : "Show full request")
                            DisclosureChevron(expanded: expanded)
                        }
                        .frame(minHeight: 44).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .font(.caption.weight(.medium)).foregroundStyle(.secondary)
                }
                if expanded {
                    let (shown, truncated) = all ? (approval.body.trimmingCharacters(in: .whitespacesAndNewlines), false)
                        : leadingLines(approval.body, detailLines)
                    // I14-4: the request wraps at every size; it never hides behind a sideways scroll.
                    Text(shown).font(structured ? VerdeTheme.mono() : VerdeTheme.ui(14)).textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, structured ? 10 : 0).padding(.vertical, structured ? 8 : 0)
                    .background(structured ? VerdeTheme.alternate : .clear, in: RoundedRectangle(cornerRadius: 8))
                    HStack(spacing: 16) {
                        if truncated { Button { disclosure.setFlag(key + ":all", true) } label: { TargetText("Show all \(countLines(approval.body)) lines") } }
                    }
                    .font(VerdeTheme.ui(13, bold: true)).foregroundStyle(VerdeTheme.accent).buttonStyle(.plain)
                }
            }
        }
    }
}

/// Top-of-transcript strip: while an approval is pending and its card is off screen, a tap jumps to
/// it; after an approval leaves, a short notice says how it was resolved.
struct ApprovalBanner: View {
    let approval: ChatApproval?
    let cardVisible: Bool
    let controller: ApprovalController
    let onJump: () -> Void

    var body: some View {
        Group {
            if let outcome = controller.outcome, approval == nil || outcome.outcome.important {
                Text(outcome.outcome.text).font(.subheadline.weight(.medium)).multilineTextAlignment(.center)
                    .padding(.horizontal, 14).padding(.vertical, 8)
                    .background(VerdeTheme.panel, in: RoundedRectangle(cornerRadius: 18))
                    .accessibilityIdentifier("approval-outcome")
                    .onAppear { ApprovalAnnouncer.post(ApprovalAnnouncement(text: outcome.outcome.text, urgent: outcome.outcome.important)) }
                    .id(outcome.serial)
            } else if let approval, !cardVisible {
                let phase = approvalPhase(approval, controller.local)
                Button(action: onJump) {
                    HStack(spacing: 8) {
                        Circle().fill(VerdeTheme.warning).frame(width: 8, height: 8)
                        Text(phase.canDecide ? "Needs approval · \(approvalTitle(approval))" : phaseText(phase) ?? "Needs approval")
                            .font(.subheadline.weight(.medium)).lineLimit(1)
                        Text("View").font(.subheadline.weight(.semibold)).foregroundStyle(VerdeTheme.warning)
                    }
                    .padding(.horizontal, 14).padding(.vertical, 10)
                    .background(VerdeTheme.panel, in: Capsule())
                    .shadow(radius: 3)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("approval-banner")
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 6)
    }
}

/// A text button label whose hit area is at least 44 points tall (a plain button only hits its text).
private struct TargetText: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View { Text(text).frame(minWidth: 44, minHeight: 44).contentShape(Rectangle()) }
}
