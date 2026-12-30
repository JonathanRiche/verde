import Foundation
import Observation

struct ComposerToken: Equatable {
    let range: NSRange
    let query: String
    let marker: String
}

/// UTF-16 ranges match UITextView selection, including text containing emoji.
func composerToken(_ text: String, caret: Int) -> ComposerToken? {
    if let mention = detectMentionTrigger(text, caretUTF16: caret) {
        return mention
    }
    let value = text as NSString
    guard caret >= 0, caret <= value.length else { return nil }
    let prefix = value.substring(to: caret) as NSString
    var start = prefix.length
    while start > 0, let scalar = UnicodeScalar(prefix.character(at: start - 1)), !CharacterSet.whitespacesAndNewlines.contains(scalar) { start -= 1 }
    let word = prefix.substring(from: start)
    guard let marker = word.first, marker == "/" && start == 0 else { return nil }
    return ComposerToken(range: NSRange(location: start, length: caret - start), query: String(word.dropFirst()), marker: String(marker))
}

/// How a message sent while a turn runs reaches the agent.
typealias FollowupKind = EventFollowupSubmitKind

extension EventFollowupSubmitKind {
    var label: String {
        switch self {
        case .ask: return "Ask"
        case .steer: return "Steer"
        case .interrupt: return "Interrupt & steer"
        case .queue: return "Queue"
        }
    }
    var hint: String {
        switch self {
        case .ask: return "Ask without interrupting"
        case .steer: return "Steer the current reply"
        case .interrupt: return "Interrupts and continues with this"
        case .queue: return "Queue after the current reply"
        }
    }
    /// The Send button's long-press alternative.
    var insteadLabel: String { self == .ask ? hint : label + " instead" }
}

/// Providers whose daemon bridge steers a running reply natively.
private let nativeSteerProviders: Set<String> = ["codex", "claude", "pi", "fx", "antigravity"]

func composerFollowupKind(provider: String?, images: Bool) -> FollowupKind {
    !images && nativeSteerProviders.contains(provider ?? "") ? .steer : .queue
}

/// The other ways to send while a turn runs (long-press on Send).
func followupAlternatives(provider: String?, images: Bool, canAsk: Bool) -> [FollowupKind] {
    var choices: [FollowupKind] = canAsk && !images ? [.ask, .interrupt] : [.interrupt]
    if composerFollowupKind(provider: provider, images: images) != .queue { choices.append(.queue) }
    return choices
}

enum ComposerPicker: String, CaseIterable, Identifiable {
    case provider, model, effort, access, speed
    var id: String { rawValue }
}

/// A draft image's name in the strip, the same as Android: "Photo" alone, else "Photo 3".
func composerImageName(index: Int, of count: Int) -> String { count > 1 ? "Photo \(index + 1)" : "Photo" }

/// What VoiceOver reads for a draft image (S44): "Photo 3 of 16", or "Photo" alone.
func composerImageSpokenName(index: Int, of count: Int) -> String { count > 1 ? "Photo \(index + 1) of \(count)" : "Photo" }

/// "16 photos" above the strip.
func composerImageCount(_ count: Int) -> String { count == 1 ? "1 photo" : "\(count) photos" }

/// Android's wording when a pick goes over the per-message limit.
let composerImageLimitNotice = "Up to \(ComposerModel.maxImages) images per message."

/// How many of `picked` images fit beside `existing` ones, and whether some were left out.
func composerImagesThatFit(picked: Int, existing: Int, max: Int = ComposerModel.maxImages) -> (take: Int, overLimit: Bool) {
    let room = Swift.max(0, max - existing)
    let take = Swift.min(picked, room)
    return (take, picked > take)
}

/// `comment` appended to `draft` on a new line (client_core `diff_comment.formatDraft`'s rule).
func appendDraftText(_ draft: String, _ comment: String) -> String {
    draft + (draft.isEmpty || draft.hasSuffix("\n") ? "" : "\n") + comment
}

/// The core owns persisted drafts and submission state. One ordered lane prevents a late
/// debounce from overwriting a newer draft or overtaking a send.
@MainActor @Observable
final class ComposerModel {
    /// Per photo after re-encoding. Each `draft_set` carries only the newly added photo (earlier
    /// ones go by reference), so this keeps that event's base64 inside the core's 1 MiB input.
    static let maxImageBytes = 700 * 1024
    /// The host's own limit: packages/headless/src/attachment_protocol.zig MAX_ATTACHMENTS_PER_TURN
    /// (16; the sessionizer rejects more). At `maxImageBytes` each, a full turn stays far below the
    /// host's 256 MB pending cap.
    static let maxImages = 16

    let chat: TranscriptModel
    /// The draft as typed. Written only by `put`. Only the field itself may read `text` or `selection`
    /// while drawing: every key changes them. Everything around the field reads what follows from them
    /// (`isEmpty`, `hasWords`, `command`, `token`), so a key that changes none of it redraws only the field.
    private(set) var text = ""
    private(set) var selection = NSRange(location: 0, length: 0)
    private(set) var isEmpty = true
    /// More than spaces and line breaks.
    private(set) var hasWords = false
    /// The first two characters when the draft starts like a command ("/" or "!"), else empty.
    private(set) var command = ""
    /// The `@` or `/` word at the caret.
    private(set) var token: ComposerToken?
    private(set) var busy = false
    /// "Preparing images… 3 of 16" while a multi-pick loads and uploads (I15-1).
    var attachProgress: String?
    private(set) var pendingSelection: ChatSelection?
    private var selectionVersion = 0
    private var selectionReceipt: String?
    var notice: String?
    /// Bumped to put the keyboard in the field (a diff comment's hand-off).
    private(set) var focusRequest = 0
    private(set) var view: ChatComposerView?
    /// The host takes replies (`chat.reply_to.v1`); Reply is hidden otherwise. Kept apart from `view`,
    /// which every draft save changes: each message row reads this.
    private(set) var canReply = false
    private(set) var previews: [String: Data] = [:]
    /// Companion and agent-chat mentions picked in the current draft; expanded to canonical
    /// `@[Title](...)` tokens via `client_core` on send.
    private(set) var draftMentions: [MentionDraftChip] = []
    private(set) var draftMentionSubtitles: [String] = []
    private var generation = 0
    private var savedGeneration = 0
    private var adopted = false
    private var debounce: Task<Void, Never>?
    private var search: Task<Void, Never>?
    private var lane: Task<Void, Never>?
    private var slashRequested = false

    init(chat: TranscriptModel) { self.chat = chat }
    var displayedSelection: ChatSelection? { pendingSelection ?? view?.selection }
    var pending: Bool { view?.send_operation?.state == "pending" }
    var canSubmit: Bool { canSendDraft(asking: false) }

    private func put(_ value: String, selection next: NSRange) {
        if selection != next { selection = next }
        if text != value {
            text = value
            if isEmpty != value.isEmpty { isEmpty = value.isEmpty }
            let words = value.unicodeScalars.contains { !CharacterSet.whitespacesAndNewlines.contains($0) }
            if hasWords != words { hasWords = words }
            let start = value.hasPrefix("/") || value.hasPrefix("!") ? String(value.prefix(2)) : ""
            if command != start { command = start }
        }
        let word = composerToken(value, caret: next.location)
        if token != word { token = word }
    }

    /// `running`: a turn is running; a view that already knows passes it, so it needn't watch the whole chat.
    func canSendDraft(asking: Bool, running: Bool? = nil) -> Bool {
        let hasContent = hasWords || !draftMentions.isEmpty ||
            !(view?.draft.attachments.isEmpty ?? true)
        guard let view, !busy, pendingSelection == nil, !pending, hasContent else { return false }
        let running = running ?? (chat.state.turn != nil)
        if asking {
            guard running, view.can_ask, view.provider_ready else { return false }
            return (!command.hasPrefix("!") || command.hasPrefix("!!")) && (!command.hasPrefix("/") || command.hasPrefix("//"))
        }
        if command.hasPrefix("/") && !command.hasPrefix("//") { return view.provider_ready }
        if running { return view.provider_ready && (view.followup.map(visibleFollowup) != true || command.hasPrefix("!")) }
        return view.can_send
    }

    func adopt(_ next: ChatComposerView?) {
        guard let next else { return }
        // The same projection arrives twice after every draft save: from the receipt and from the store.
        if view != next { view = next }
        if canReply != next.can_reply { canReply = next.can_reply }
        let kept = previews.filter { key, _ in next.draft.attachments.contains { $0.local_id == key } }
        if kept.count != previews.count { previews = kept }
        if !busy && (generation == savedGeneration || (!adopted && generation == 0)) {
            adopted = true
            if text != next.draft.text {
                put(next.draft.text, selection: NSRange(location: (next.draft.text as NSString).length, length: 0))
                if next.draft.text.isEmpty { clearDraftMentions() }
            }
        }
    }

    func edit(_ value: String, selection: NSRange) {
        guard !pending else { return }
        let typed = text != value
        put(value, selection: selection)
        if typed {
            generation += 1
            if notice != nil { notice = nil }
            debounce?.cancel()
            debounce = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(600))
                guard !Task.isCancelled else { return }
                self?.flushNow()
            }
        }
        search?.cancel()
        guard let token else { return }
        search = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(200))
            guard let self, !Task.isCancelled else { return }
            if token.marker == "@" {
                _ = await self.dispatch { id in .mention_search(EventMentionSearch(now_ms: 0, wall_time_ms: 0, intent_id: id, workspace_id: self.chat.workspaceID, thread_id: self.chat.threadID, query: token.query)) }
            } else { await self.loadSlash() }
        }
    }

    func accept(_ value: String) {
        guard let token else { return }
        let replacement = token.marker + value.trimmingCharacters(in: CharacterSet(charactersIn: token.marker)) + " "
        let next = (text as NSString).replacingCharacters(in: token.range, with: replacement)
        edit(next, selection: NSRange(location: token.range.location + (replacement as NSString).length, length: 0))
    }

    /// Accepts a ranked `@`-mention item: files insert `@path ` directly; companions and agent chats
    /// insert the readable placeholder (`@Title `) and attach a `MentionDraftChip` expanded on send.
    func acceptMentionItem(_ item: MentionRankedItem) {
        guard let token, token.marker == "@" else { return }
        if item.kind == .file {
            let path = item.path ?? item.placeholder.trimmingCharacters(in: CharacterSet(charactersIn: "@"))
            accept(path)
            return
        }
        guard let ref = ComposerMentions.ref(from: item) else {
            accept(item.title)
            return
        }
        let placeholder = item.placeholder.isEmpty ? ("@" + item.title) : item.placeholder
        let replacement = placeholder + " "
        let next = (text as NSString).replacingCharacters(in: token.range, with: replacement)
        draftMentions.append(MentionDraftChip(placeholder: placeholder, ref: ref))
        draftMentionSubtitles.append(item.subtitle)
        edit(next, selection: NSRange(location: token.range.location + (replacement as NSString).length, length: 0))
    }

    func removeDraftMention(at index: Int) {
        guard draftMentions.indices.contains(index) else { return }
        draftMentions.remove(at: index)
        if draftMentionSubtitles.indices.contains(index) {
            draftMentionSubtitles.remove(at: index)
        }
    }

    func clearDraftMentions() {
        draftMentions.removeAll()
        draftMentionSubtitles.removeAll()
    }

    func draftMentionSubtitle(at index: Int) -> String? {
        if draftMentionSubtitles.indices.contains(index), !draftMentionSubtitles[index].isEmpty {
            return draftMentionSubtitles[index]
        }
        guard draftMentions.indices.contains(index) else { return nil }
        let host = draftMentions[index].ref.host
        return host?.isEmpty == false ? host : nil
    }

    nonisolated static let askWait: Duration = .seconds(15)
    nonisolated static let addedToDraft = "Added to your draft. Send when ready."

    /// Ask-agent hand-off from the file/diff viewers: once the chat and its draft load, sends
    /// `prompt` (as a follow-up when a turn is running). An unsent draft is never replaced: the
    /// text is appended to it instead, for the user to send.
    /// `voice` marks a spoken Companion turn (see `chatSendEvent`); `send: false` only adds to the draft.
    func ask(_ prompt: String, wait: Duration = ComposerModel.askWait, voice: Bool = false, send: Bool = true) {
        Task { [weak self] in
            let deadline = ContinuousClock.now.advanced(by: wait)
            // A message still going out is waited for however long it takes: until the host answers,
            // the draft is that message, and text added to it would be dropped or send it twice.
            while let self, !self.chat.closed,
                  self.busy || self.pending || ((self.view == nil || self.chat.thread == nil) && ContinuousClock.now < deadline) {
                try? await Task.sleep(for: .milliseconds(50))
            }
            guard let self else { return }
            let ready = view != nil && chat.thread != nil
            if send, ready, let draft = view?.draft, draft.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, draft.attachments.isEmpty,
               generation == savedGeneration, text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                edit(prompt, selection: NSRange(location: (prompt as NSString).length, length: 0))
                submit(voice: voice)
                return
            }
            let before = text
            let next = before.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? prompt : before + (before.hasSuffix("\n") ? "\n" : "\n\n") + prompt
            edit(next, selection: NSRange(location: (next as NSString).length, length: 0))
            flushNow()
            notice = ready ? Self.addedToDraft : "Couldn't reach this chat yet. Your request is in the draft."
        }
    }

    /// Diff-comment hand-off from the Changes view: once the chat and its draft load, appends
    /// `comment` (client_core `diff_comment`, built against an empty draft) to the draft on a new
    /// line, the same rule the core's formatter applies, focuses the field and never sends.
    func appendComment(_ comment: String, wait: Duration = ComposerModel.askWait) {
        Task { [weak self] in
            let deadline = ContinuousClock.now.advanced(by: wait)
            while let self, self.view == nil || self.chat.thread == nil, ContinuousClock.now < deadline {
                try? await Task.sleep(for: .milliseconds(50))
            }
            guard let self else { return }
            let ready = view != nil && chat.thread != nil
            // Once loaded, the field holds the core's draft (adopted unless the user is editing).
            let next = appendDraftText(text, comment)
            edit(next, selection: NSRange(location: (next as NSString).length, length: 0))
            flushNow()
            focusRequest += 1
            notice = ready ? "Commenting on the selected lines. Finish the note and send it."
                : "Couldn't reach this chat yet. Your comment is in the draft."
        }
    }

    private func enqueue(_ action: @escaping () async -> Void) {
        let previous = lane
        lane = Task { await previous?.value; await action() }
    }

    func flushNow() {
        debounce?.cancel()
        enqueue { [self] in _ = await flush() }
    }

    /// The passage the next message replies to, from the core's projection (so it survives a
    /// resize, the companion's sheet ⇄ pane swap and a restart, like the draft).
    var reply: ChatReply? { view?.reply }

    /// Reply to a passage: the quote chip appears above the input and the keyboard comes up. The
    /// draft is untouched. Ordered after any pending draft save, so a send sees the reply.
    func setReply(messageID: String, quote: String, author: String) {
        guard canReply, !messageID.isEmpty, !quote.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        let reply = ChatReply(message_id: messageID, quote: quote, author: author)
        enqueue { [self] in _ = await dispatch { id in composerReplyEvent(intentID: id, workspaceID: chat.workspaceID, threadID: chat.threadID, reply: reply) } }
        focusRequest += 1
    }

    /// The chip's ✕: drops the quote and keeps the draft.
    func cancelReply() {
        enqueue { [self] in _ = await dispatch { id in composerReplyEvent(intentID: id, workspaceID: chat.workspaceID, threadID: chat.threadID, reply: nil) } }
    }

    private func refresh() async {
        guard let host = chat.host, let data = try? await host.query(chat.composerSelector), let next = try? JSONDecoder().decode(ComposerQuery.self, from: data).data else { return }
        adopt(next)
    }

    private func references() -> [AttachmentInput] {
        (view?.draft.attachments ?? []).map { AttachmentInput(local_id: $0.local_id, name: $0.name, mime: $0.mime, byte_size: $0.byte_size, bytes_base64: "") }
    }

    private func setDraft(_ value: String, _ attachments: [AttachmentInput]) async -> Bool {
        guard let op = await writeDraft(value, attachments) else { return false }
        return op.state != "failed"
    }

    private func writeDraft(_ value: String, _ attachments: [AttachmentInput]) async -> Operation? {
        await dispatch({ id in .draft_set(EventDraftSet(now_ms: 0, wall_time_ms: 0, intent_id: id, workspace_id: self.chat.workspaceID, thread_id: self.chat.threadID, text: value, attachments: attachments)) }, retainFailure: true)
    }

    private func flush() async -> Bool {
        guard generation != savedGeneration else { return true }
        let revision = generation
        let value = text
        guard await setDraft(value, references()) else { return false }
        savedGeneration = revision
        return true
    }

    /// Receipts are read directly from the actor; UI publications may still be queued.
    private func dispatch(_ event: (String) -> Event, wait: Bool = false, retainFailure: Bool = false) async -> Operation? {
        guard let host = chat.host else { notice = "The host is unavailable. Your draft is kept."; return nil }
        let id = UUID().uuidString
        do {
            try await host.send(event(id))
            let deadline = ContinuousClock.now.advanced(by: .seconds(30))
            repeat {
                let bytes = try await host.query("operations")
                let op = try JSONDecoder().decode(OperationsQuery.self, from: bytes).data?.items.first { $0.intent_id == id }
                if let op, op.state != "pending" || !wait || ContinuousClock.now >= deadline {
                    await refresh()
                    if op.state == "failed" { notice = op.error?.message ?? "The action failed. Your draft is kept."; return retainFailure ? op : nil }
                    return op
                }
                if !wait || ContinuousClock.now >= deadline { break }
                try await Task.sleep(for: .milliseconds(50))
            } while !Task.isCancelled
            notice = "The action's result is not yet known. Check the chat before retrying."
        } catch { notice = "The action could not be submitted. Your draft is kept." }
        return nil
    }

    private func action(_ body: @escaping () async -> Void) {
        guard !busy, pendingSelection == nil else { return }
        busy = true
        notice = nil
        debounce?.cancel()
        enqueue { [self] in
            await body()
            busy = false
            await refresh()
        }
    }

    func submit() { submit(voice: false) }

    /// `followup` overrides how a message sent during a running turn is delivered.
    func submit(voice: Bool, followup: FollowupKind? = nil) {
        chat.noteOwnSend()
        guard canSendDraft(asking: followup == .ask) else { return }
        let chipsToSend = draftMentions
        let subtitlesToSend = draftMentionSubtitles
        let preExpandText = text
        if !chipsToSend.isEmpty {
            let expanded = ComposerMentions.expand(draft: text, chips: chipsToSend)
            put(expanded, selection: NSRange(location: (expanded as NSString).length, length: 0))
            generation += 1
            clearDraftMentions()
        }
        action { [self] in
            guard await flush(), let view else {
                if !chipsToSend.isEmpty {
                    put(preExpandText, selection: NSRange(location: (preExpandText as NSString).length, length: 0))
                    draftMentions = chipsToSend
                    draftMentionSubtitles = subtitlesToSend
                    generation += 1
                }
                return
            }
            let original = view.draft.text
            if original.hasPrefix("/") && !original.hasPrefix("//") {
                await loadSlash()
                let parts = original.split(maxSplits: 1, whereSeparator: \.isWhitespace)
                let name = String(parts.first ?? "").trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                guard let command = self.view?.catalogs.slash.first(where: { $0.label.trimmingCharacters(in: CharacterSet(charactersIn: "/")) == name }), command.enabled else { notice = "That command isn't available for this provider."; return }
                if let op = await dispatch({ id in .slash_run(EventSlashRun(now_ms: 0, wall_time_ms: 0, intent_id: id, workspace_id: chat.workspaceID, thread_id: chat.threadID, command: command.id, args: parts.count > 1 ? String(parts[1]) : "")) }, wait: true), op.state != "pending", text == original, generation == savedGeneration {
                    _ = await setDraft("", references())
                }
                return
            }
            if original.hasPrefix("//") { guard await setDraft(String(original.dropFirst()), references()) else { return } }
            guard let current = self.view else { return }
            if followup == .ask || (chat.state.turn != nil && !(original.hasPrefix("!") && !original.hasPrefix("!!"))) {
                _ = await dispatch { id in .followup_submit(EventFollowupSubmit(now_ms: 0, wall_time_ms: 0, intent_id: id, workspace_id: chat.workspaceID, thread_id: chat.threadID, draft_revision: current.draft.revision, kind: followup ?? composerFollowupKind(provider: current.selection.provider, images: !current.draft.attachments.isEmpty), voice: voice)) }
            } else {
                _ = await dispatch { id in chatSendEvent(intentID: id, workspaceID: chat.workspaceID, threadID: chat.threadID, draftRevision: current.draft.revision, voice: voice) }
            }
        }
    }

    private func loadSlash() async {
        guard !slashRequested else { return }
        slashRequested = true
        if await dispatch({ id in .slash_search(EventSlashSearch(now_ms: 0, wall_time_ms: 0, intent_id: id, workspace_id: chat.workspaceID, thread_id: chat.threadID, query: "")) }, wait: true) == nil { slashRequested = false }
    }

    func select(_ picker: ComposerPicker, _ value: String) {
        guard !busy, !pending, var next = displayedSelection else { return }
        switch picker {
        case .provider: next = ChatSelection(provider: value, access: next.access)
        case .model: next.model = value
        case .effort: next.effort = value
        case .access: next.access = value
        case .speed: next.speed = value
        }
        selectionReceipt = nil
        selectionVersion += 1
        let version = selectionVersion
        pendingSelection = next
        notice = nil
        // All saves share the ordered lane with draft writes. Unlike a send,
        // another picker change is accepted while this save awaits its receipt.
        enqueue { [self] in
            var result = await choose(next)
            if result?.state == "failed", result?.error?.code == "invalid_selection", picker == .model {
                next.effort = nil; next.speed = nil
                result = await choose(next)
            }
            if result?.state == "succeeded" { slashRequested = false }
            guard version == selectionVersion else { return }
            if result?.state == "pending" {
                selectionReceipt = result?.intent_id
                notice = "This setting is still saving. Wait for confirmation before sending."
                settleSelection(chat.latestOperations)
                return
            }
            // dispatch refreshed the confirmed projection before this handoff.
            pendingSelection = nil
            if result?.state == "succeeded" { notice = nil }
        }
    }

    func settleSelection(_ operations: [CoreOperation]) {
        guard let id = selectionReceipt, let result = operations.first(where: { $0.intent_id == id }), result.state != "pending" else { return }
        selectionReceipt = nil
        pendingSelection = nil
        notice = result.state == "failed" ? result.error?.message ?? "The setting could not be saved." : nil
    }

    /// The companion couldn't save `refused`: shows `saved` again, and says `why`. A choice made
    /// since then is left alone.
    func selectionRefused(_ refused: ChatSelection, saved: ChatSelection, why: String) {
        enqueue { [self] in
            guard var next = displayedSelection, sameBrain(next, refused) else { return }
            let version = selectionVersion
            next = ChatSelection(provider: saved.provider, model: saved.model, effort: saved.effort, access: next.access, speed: saved.speed)
            let result = await choose(next)
            // The saved model may no longer offer the saved effort or speed.
            if result?.state == "failed", result?.error?.code == "invalid_selection" {
                next.effort = nil; next.speed = nil
                _ = await choose(next)
            }
            guard version == selectionVersion else { return }
            selectionReceipt = nil
            pendingSelection = nil
            notice = why
        }
    }

    private func sameBrain(_ a: ChatSelection, _ b: ChatSelection) -> Bool {
        a.provider == b.provider && a.model == b.model && a.effort == b.effort && a.speed == b.speed
    }

    private func choose(_ next: ChatSelection) async -> Operation? {
        await dispatch({ id in .composer_select(EventComposerSelect(now_ms: 0, wall_time_ms: 0,
            intent_id: id, workspace_id: chat.workspaceID, thread_id: chat.threadID,
            provider: next.provider, model: next.model, effort: next.effort, access: next.access, speed: next.speed)) }, wait: true, retainFailure: true)
    }

    func confirmShell(_ confirmation: ChatShellConfirmation, accept: Bool) {
        action { [self] in
            let original = text
            if let op = await dispatch({ id in .shell_confirm(EventShellConfirm(now_ms: 0, wall_time_ms: 0, intent_id: id, confirmation_id: confirmation.id, accept: accept)) }), op.state != "failed", accept, original == text, generation == savedGeneration {
                _ = await setDraft("", references())
            }
        }
    }

    func attach(_ bytes: Data) {
        attachAttachments([.init(name: "Photo.jpg", mime: "image/jpeg", data: bytes)])
    }

    /// Attachments already on the draft, for the pickers' selection limit.
    var attachedImageCount: Int { view?.draft.attachments.count ?? 0 }

    struct PickedAttachment {
        enum Source {
            case bytes(Data)
            case video(PickedVideo)

            var byteCount: Int {
                switch self {
                case .bytes(let data): return data.count
                case .video(let file): return file.byteCount
                }
            }
        }

        let name: String
        let mime: String
        let source: Source

        init(name: String, mime: String, source: Source) {
            self.name = name
            self.mime = mime
            self.source = source
        }

        init(name: String, mime: String, data: Data) {
            self.init(name: name, mime: mime, source: .bytes(data))
        }
    }

    func attachAttachments(_ items: [PickedAttachment], skipped: String? = nil) {
        attachPickedMedia(count: items.count, skipped: skipped) { items[$0] }
    }

    /// Prepare and stage each item in order. The picker file can be released as soon as
    /// the core owns its bytes, including when a later upload needs to be retried.
    func attachPickedMedia(count: Int, skipped: String? = nil, prepare: @escaping @MainActor (Int) async throws -> PickedAttachment) {
        guard count > 0 else { if let skipped { notice = skipped }; return }
        enqueue { [self] in
            busy = true
            notice = nil
            defer { busy = false; attachProgress = nil }
            guard await flush() else { notice = "The attachments couldn't be added. Try again."; return }
            var attached = references()
            let fit = composerImagesThatFit(picked: count, existing: attached.count)
            var issues = [skipped].compactMap { $0 }
            func addIssue(_ message: String) {
                if !issues.contains(message) { issues.append(message) }
            }

            for index in 0..<fit.take {
                attachProgress = "Preparing attachments… \(index + 1) of \(fit.take)"
                let item: PickedAttachment
                do {
                    item = try await prepare(index)
                } catch PickedVideo.ImportError.tooLarge {
                    addIssue("Files up to 25 MB can be attached.")
                    continue
                } catch PickedVideo.ImportError.unreadablePhoto {
                    addIssue("This image couldn't be opened.")
                    continue
                } catch {
                    addIssue("This video couldn't be opened.")
                    continue
                }
                let isImage = item.mime.hasPrefix("image/")
                let byteCount = item.source.byteCount
                let limit = isImage ? Self.maxImageBytes : SharedAttachmentSupport.maxFileBytes
                guard byteCount > 0, byteCount <= limit else {
                    addIssue(isImage ? "This image is too large to attach." : "Files up to 25 MB can be attached.")
                    continue
                }
                let localID = (isImage ? "img-" : "file-") + UUID().uuidString
                guard let host = chat.host else { addIssue("The host is unavailable. Your draft is kept."); break }
                let b64: String
                attachProgress = "Adding attachments… \(index + 1) of \(fit.take)"
                do {
                    switch item.source {
                    case .bytes(let data) where byteCount <= SharedAttachmentSupport.inlineThresholdBytes:
                        b64 = data.base64EncodedString()
                    case .bytes(let data):
                        try await stageDraftAttachmentBytes(host: host, localID: localID, data: data)
                        b64 = ""
                    case .video(let video):
                        try await video.readChunks { offset, chunk in
                            try await stageDraftAttachmentChunk(host: host, localID: localID, offset: offset, data: chunk)
                        }
                        b64 = ""
                    }
                } catch {
                    try? await stageDraftAttachmentChunk(host: host, localID: localID, offset: 0, data: Data())
                    addIssue("Couldn't attach \(item.name).")
                    continue
                }
                let added = AttachmentInput(local_id: localID, name: item.name, mime: item.mime,
                                            byte_size: String(byteCount), bytes_base64: b64)
                guard let op = await writeDraft(text, attached + [added]) else {
                    addIssue(notice ?? "Some attachments couldn't be added. Try again.")
                    break
                }
                if op.state == "failed" {
                    if b64.isEmpty { try? await stageDraftAttachmentChunk(host: host, localID: localID, offset: 0, data: Data()) }
                    addIssue(op.error?.message ?? "Couldn't attach \(item.name).")
                    continue
                }
                attached.append(.init(local_id: localID, name: item.name, mime: item.mime,
                                      byte_size: added.byte_size, bytes_base64: ""))
                if isImage, case .bytes(let data) = item.source {
                    previews[localID] = data
                    LocalAttachmentPreviews.shared.put(localID, data)
                }
            }
            if fit.overLimit { addIssue(composerImageLimitNotice) }
            notice = issues.isEmpty ? nil : issues.joined(separator: " ")
            await refresh()
        }
    }

    /// Remove on a failed message (S19): drops the kept draft (text and images) and its notice.
    func discardDraft() {
        action { [self] in
            put("", selection: NSRange(location: 0, length: 0))
            clearDraftMentions()
            generation += 1
            if await setDraft("", []) { savedGeneration = generation }
            notice = nil
        }
    }

    func detach(_ id: String) { action { [self] in if await flush() { _ = await setDraft(text, references().filter { $0.local_id != id }) } } }

    func followup(_ verb: String, _ followup: ChatFollowup) {
        action { [self] in
            guard await flush() else { return }
            _ = await dispatch { id in
                switch verb {
                case "retry": return .followup_retry(EventFollowupRetry(now_ms: 0, wall_time_ms: 0, intent_id: id, workspace_id: chat.workspaceID, thread_id: chat.threadID, followup_id: followup.id))
                case "send_again": return .followup_send_again(EventFollowupSendAgain(now_ms: 0, wall_time_ms: 0, intent_id: id, workspace_id: chat.workspaceID, thread_id: chat.threadID, followup_id: followup.id))
                case "dismiss": return .followup_dismiss(EventFollowupDismiss(now_ms: 0, wall_time_ms: 0, intent_id: id, workspace_id: chat.workspaceID, thread_id: chat.threadID, followup_id: followup.id, restore_to_draft: false))
                case "dismiss_draft": return .followup_dismiss(EventFollowupDismiss(now_ms: 0, wall_time_ms: 0, intent_id: id, workspace_id: chat.workspaceID, thread_id: chat.threadID, followup_id: followup.id, restore_to_draft: true))
                case "pull": return .followup_pull_back(EventFollowupPullBack(now_ms: 0, wall_time_ms: 0, intent_id: id, workspace_id: chat.workspaceID, thread_id: chat.threadID, followup_id: followup.id))
                default: return .followup_cancel(EventFollowupCancel(now_ms: 0, wall_time_ms: 0, intent_id: id, workspace_id: chat.workspaceID, thread_id: chat.threadID, followup_id: followup.id))
                }
            }
        }
    }
}

/// The `send` intent. `voice` asks the core to tell the companion the user spoke and will hear the
/// reply (short, spoken-friendly answers).
func chatSendEvent(intentID: String, workspaceID: String, threadID: String, draftRevision: String, voice: Bool) -> Event {
    .send(EventSend(now_ms: 0, wall_time_ms: 0, intent_id: intentID, workspace_id: workspaceID, thread_id: threadID,
                    draft_revision: draftRevision, voice: voice))
}

/// `composer_reply` (`chat.reply_to.v1`): `reply` sets the passage the next message quotes; nil
/// clears it (an empty message ID). The core keeps it with the draft and bounds the quote.
func composerReplyEvent(intentID: String, workspaceID: String, threadID: String, reply: ChatReply?) -> Event {
    .composer_reply(EventComposerReply(now_ms: 0, wall_time_ms: 0, intent_id: intentID, workspace_id: workspaceID, thread_id: threadID,
                                       message_id: reply?.message_id ?? "", quote: reply?.quote ?? "", author: reply?.author ?? ""))
}

/// A confirmed inline steer is retained by core as a receipt, not pending UI.
func visibleFollowup(_ followup: ChatFollowup) -> Bool {
    !(followup.state == "sent_inline" && followup.delivery == "accepted")
}
