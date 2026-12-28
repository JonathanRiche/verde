import SwiftUI

/*
 * Reply to a passage (`chat.reply_to.v1`): Reply in a message's long-press menu (the whole
 * message) and in the Select text menu (the selection) sets the core's pending reply with
 * `composer_reply`; the composer shows it as a quote chip with ✕, and the sent user row shows
 * the quote from its `reply_to`. Everything comes from the owning device's core projection, so
 * it survives resizes, the companion's sheet ⇄ pane swap, restarts and reopening the chat.
 * Quoted text stays in memory and the core; it is never logged.
 */

/// A transcript item to scroll to (a quote's source message). The nonce lets a second tap on
/// the same quote scroll again.
struct TranscriptReveal: Equatable {
    let itemID: String
    let nonce = UUID()
}

/// The transcript item that shows `messageID` (its message ID, else its row ID, as reactions
/// use), or nil when that message isn't among the loaded rows.
func transcriptItemID(forMessage messageID: String, in items: [TranscriptItem]) -> String? {
    for item in items {
        if case .message(let row) = item, reactionMessageID(row) == messageID || row.id == messageID { return item.id }
        if case .crewExchange(_, let rows) = item, rows.contains(where: { reactionMessageID($0) == messageID || $0.id == messageID }) { return item.id }
    }
    return nil
}

/// Reply is offered on settled messages with text when the host takes replies.
func replyable(_ row: ChatRow, text: String, canReply: Bool) -> Bool {
    canReply && row.delivery == "committed" && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
}

/// "Replying to Codex" (an unnamed author reads "Replying to a message").
func replyChipTitle(_ author: String) -> String {
    let name = author.trimmingCharacters(in: .whitespacesAndNewlines)
    return name.isEmpty ? "Replying to a message" : "Replying to " + name
}

/// What VoiceOver reads for the chip: "Replying to Codex: <excerpt>", the excerpt cut near 300
/// characters so a long quote doesn't run on.
func replyChipAccessibility(_ reply: ChatReply) -> String {
    let quote = reply.quote.trimmingCharacters(in: .whitespacesAndNewlines)
    let excerpt = quote.count > 300 ? String(quote.prefix(300)) + "…" : quote
    return replyChipTitle(reply.author) + ": " + excerpt
}

/// The device a quote came from, when it isn't the chat's own: `hostID` is the source host's
/// runtime ID; nil for the same device, an unknown one, or an optimistic row (no ID yet).
func replyQuoteDevice(_ hostID: String?, ownRuntimeID: String?, devices: [(runtimeID: String?, label: String)]) -> String? {
    guard let hostID, !hostID.isEmpty, hostID != ownRuntimeID else { return nil }
    return devices.first { $0.runtimeID == hostID }?.label
}

/// The quote block's first line: "Codex", or "Codex · SLS" when it came from another device.
func replyQuoteHeader(author: String, device: String?) -> String {
    let name = author.trimmingCharacters(in: .whitespacesAndNewlines)
    return rowSubtitle([name.isEmpty ? "Earlier message" : name, device]) ?? "Earlier message"
}

/// The composer's pending reply: who is quoted and up to three lines of the excerpt, with ✕ to
/// cancel (the draft is kept). Tapping it shows the quoted message when it is loaded.
struct ReplyChip: View {
    let reply: ChatReply
    let show: () -> Bool
    let cancel: () -> Void
    @State private var missing = false

    var body: some View {
        HStack(alignment: .center, spacing: 4) {
            Button(action: reveal) {
                HStack(alignment: .top, spacing: 8) {
                    RoundedRectangle(cornerRadius: 1.5).fill(VerdeTheme.accent).frame(width: 3)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(replyChipTitle(reply.author)).font(VerdeTheme.ui(12, bold: true)).foregroundStyle(VerdeTheme.muted)
                        Text(reply.quote).font(VerdeTheme.ui(13)).foregroundStyle(VerdeTheme.text).lineLimit(3)
                            .multilineTextAlignment(.leading)
                        if missing {
                            Text("Earlier message not loaded").font(VerdeTheme.ui(11)).foregroundStyle(VerdeTheme.warning)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .fixedSize(horizontal: false, vertical: true)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .hoverEffect()
            .accessibilityLabel(replyChipAccessibility(reply))
            .accessibilityHint("Shows the quoted message.")
            .accessibilityIdentifier("reply-chip")
            Button(action: cancel) {
                Image(systemName: "xmark").font(.system(size: 13, weight: .semibold)).foregroundStyle(VerdeTheme.muted)
                    .frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .hoverEffect()
            .accessibilityLabel("Cancel reply")
            .accessibilityIdentifier("reply-chip-cancel")
        }
        .padding(.leading, 10).padding(.vertical, 4)
        .background(VerdeTheme.alternate, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(VerdeTheme.border))
    }

    private func reveal() {
        guard !show() else { return }
        flashMissing($missing)
    }
}

/// The quote above a sent message: who wrote it (and the device, when not this chat's) and the
/// excerpt as selectable text. The header (or a tap on the block) scrolls to the source.
struct ReplyQuoteBlock: View {
    let reply: ChatReplyTo
    let device: String?
    let show: () -> Bool
    @State private var missing = false

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Button(action: reveal) {
                Label(replyQuoteHeader(author: reply.author, device: device), systemImage: "arrowshape.turn.up.left")
                    .font(VerdeTheme.ui(11, bold: true)).foregroundStyle(VerdeTheme.muted).lineLimit(1)
                    .frame(minHeight: 28).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .hoverEffect()
            .accessibilityLabel(replyChipTitle(reply.author) + (device.map { " on " + $0 } ?? ""))
            .accessibilityHint("Shows the quoted message.")
            .accessibilityIdentifier("reply-quote-source")
            Text(reply.quote).font(VerdeTheme.ui(13)).foregroundStyle(VerdeTheme.text.opacity(0.85)).lineLimit(6)
                .textSelection(.enabled)
                .accessibilityIdentifier("reply-quote-text")
            if missing {
                Text("Earlier message not loaded").font(VerdeTheme.ui(11)).foregroundStyle(VerdeTheme.warning)
            }
        }
        .padding(.leading, 10).padding(.trailing, 8).padding(.bottom, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay(alignment: .leading) { RoundedRectangle(cornerRadius: 1.5).fill(VerdeTheme.accent).frame(width: 3) }
        .background(VerdeTheme.alternate.opacity(0.7), in: RoundedRectangle(cornerRadius: 6))
        .contentShape(Rectangle())
        .onTapGesture(perform: reveal)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("reply-quote")
    }

    private func reveal() {
        guard !show() else { return }
        flashMissing($missing)
    }
}

/// Shows "Earlier message not loaded" for a few seconds (announced to VoiceOver).
@MainActor private func flashMissing(_ missing: Binding<Bool>) {
    missing.wrappedValue = true
    if UIAccessibility.isVoiceOverRunning { UIAccessibility.post(notification: .announcement, argument: "Earlier message not loaded") }
    Task { @MainActor in
        try? await Task.sleep(for: .seconds(3))
        missing.wrappedValue = false
    }
}
